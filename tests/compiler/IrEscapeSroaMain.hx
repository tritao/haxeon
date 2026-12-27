import compiler.Frontend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.passes.scalars.IrScalarReplacement;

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
			fields: [
				{name: "inner", type: Obj(SymbolTable.intern("Pair"))},
				{name: "next", type: Obj(SymbolTable.intern("Holder"))}
			]
		};
		var vec:IrObject = {
			name: "Vec",
			base: null,
			isValue: true,
			interfaces: [],
			methods: [],
			fields: [{name: "x", type: I32}]
		};
		var bufBox:IrObject = {
			name: "BufBox",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [
				{name: "handle", type: Abstract(SymbolTable.intern("hx_string_buffer"))},
				{name: "len", type: I32}
			]
		};
		var nestedStyle:IrObject = {
			name: "NestedStyle",
			base: null,
			isValue: true,
			interfaces: [],
			methods: [],
			fields: [
				{name: "axis", type: Obj(SymbolTable.intern("Vec"))},
				{name: "flag", type: Bool},
				{name: "extra", type: I32}
			]
		};
		return [pair, subPair, holder, vec, bufBox, nestedStyle];
	}

	static function makeEnums():Array<IrEnum> {
		var opt:IrEnum = {
			name: "Opt",
			cases: [{name: "None", params: []}, {name: "Some", params: [I32, I32]}]
		};
		var boxOpt:IrEnum = {
			name: "BoxOpt",
			cases: [{name: "Empty", params: []}, {name: "Wrap", params: [Obj(SymbolTable.intern("Pair"))]}]
		};
		var vecOpt:IrEnum = {
			name: "VecOpt",
			cases: [{name: "NoVec", params: []}, {name: "SomeVec", params: [Obj(SymbolTable.intern("Vec"))]}]
		};
		return [opt, boxOpt, vecOpt];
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
		fn.freeze(new compiler.ir.IrBodyBuilder());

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
		var unwrapped = cb.enumField(wrapped, 1, 0, Obj(SymbolTable.intern("Pair")));
		var outer = cb.newObject("Holder");
		cb.fieldSet(outer, "inner", unwrapped);
		var loaded = cb.fieldGet(outer, "inner", Obj(SymbolTable.intern("Pair")));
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
		var fRet = b.finish("escReturn", Obj(SymbolTable.intern("Pair")), Ordinary);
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
		var dst = b.argument("dst", Obj(SymbolTable.intern("Holder")));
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
		var arr = b.argument("arr", Array(Obj(SymbolTable.intern("Pair"))));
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
		var other = b.argument("other", Obj(SymbolTable.intern("Pair")));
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
			existing = b.argument("existing", Obj(SymbolTable.intern("Pair"))),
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
		var merged = b.phi(Obj(SymbolTable.intern("Pair")), [
			{block: l.id, value: phiObj},
			{block: r.id, value: existing}
		]);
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
		var fEnumRet = b.finish("escEnumRet", Enum(SymbolTable.intern("Opt")), Ordinary);
		expect(runPass(fEnumRet) == fEnumRet, "returned MakeEnum must be preserved");

		b = new IrBuilder();
		var otherEnum = b.argument("other", Enum(SymbolTable.intern("Opt")));
		var cmpEnum = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.returnValue(b.equal(cmpEnum, otherEnum));
		var fEnumCmp = b.finish("escEnumCmp", Bool, Ordinary);
		expect(runPass(fEnumCmp) == fEnumCmp, "compared MakeEnum must be preserved");
	}

	static function testReadAcrossHandler():Void {
		function build(writeInside:Bool):IrFunction {
			var b = new IrBuilder();
			var x = b.argument("x", I32), fail = b.argument("fail", Bool);
			var obj = b.newObject("Pair");
			b.fieldSet(obj, "x", x);
			var handler = b.createBlock(), after = b.createBlock(), protectedBlock = b.createBlock();
			var raise = b.createBlock(), done = b.createBlock();
			b.beginTry(handler, after);
			b.jump(protectedBlock);
			b.select(protectedBlock);
			if (writeInside)
				b.fieldSet(obj, "y", x);
			b.branch(fail, raise, done);
			b.select(raise);
			b.throwValue(b.toDyn(x));
			b.select(done);
			b.endTry(handler);
			b.jump(after);
			b.select(handler);
			b.caught();
			b.returnValue(b.fieldGet(obj, "y", I32));
			b.select(after);
			b.returnValue(b.fieldGet(obj, "x", I32));
			return b.finish("readAcrossHandler", I32, Ordinary);
		}
		var mutable = build(true);
		IrVerifier.verify(makeProgram([mutable]));
		expect(runPass(mutable, false) == mutable, "a protected write can reach the catch and must be preserved");
		var out = runPass(build(false), false);
		expect(IrRows.count(out, IrOpcode.NewObject) == 0, "read-only object across a handler should be eliminated");
		expect(IrRows.count(out, IrOpcode.FieldGet) == 0, "both normal and catch reads should be forwarded");
		var program = makeProgram([out]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("readAcrossHandler", [42, false]) == 42, "wrong field after try");
		expect(interp.run("readAcrossHandler", [42, true]) == 0, "wrong field default in catch");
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

		for (mask in [127, 255]) {
			var mb = new IrBuilder(), input = mb.argument("x", I32);
			var array = mb.call("__array_alloc_i8", [mb.constInt(2)], Array(I8));
			mb.arraySet(array, mb.constInt(0), mb.bitAnd(mb.constInt(mask), input));
			mb.returnValue(mb.arrayGet(array, mb.constInt(0), I32));
			var result = runPass(mb.finish("arrMasked", I32, Ordinary), false);
			expect(IrRows.count(result, IrOpcode.ArraySet) == 0, "masked array store should be eliminated");
			expect(IrRows.count(result, IrOpcode.ShiftRight) == (mask == 127 ? 0 : 1),
				'I8 sign extension for mask $mask');
		}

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
		var objArr = cb.call("__array_alloc_ref", [cb.constInt(2)], Array(Obj(SymbolTable.intern("Pair"))));
		cb.arraySet(objArr, cb.constInt(0), pair);
		var got = cb.arrayGet(objArr, cb.constInt(0), Obj(SymbolTable.intern("Pair")));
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

		// e. The scalar budget counts distinct reads, independent of length.
		b = new IrBuilder();
		var bigArr = b.call("__array_alloc_i32", [b.constInt(9)], Array(I32));
		b.returnValue(b.arraySize(bigArr));
		var fBig = b.finish("arrBig", I32, Ordinary);
		var sizeOnly = runPass(fBig, false);
		expect(IrRows.count(sizeOnly, IrOpcode.Call) == 0, "size-only array should be eliminated");
		expect(new IrInterpreter(makeProgram([sizeOnly])).run("arrBig", []) == 9, "preserve logical length");

		b = new IrBuilder();
		var dense = b.call("__array_alloc_i32", [b.constInt(64)], Array(I32));
		var sum = b.constInt(0);
		for (i in 0...9)
			sum = b.add(sum, b.arrayGet(dense, b.constInt(i), I32));
		b.returnValue(sum);
		var fDense = b.finish("arrDense", I32, Ordinary);
		expect(runPass(fDense, false) == fDense, "nine distinct reads exceed the scalar budget");

		b = new IrBuilder();
		var huge = b.call("__array_alloc_i32", [b.constInt(0x7fffffff)], Array(I32));
		b.returnValue(b.arraySize(huge));
		var fHuge = b.finish("arrHuge", I32, Ordinary);
		expect(runPass(fHuge, false) == fHuge, "oversized allocations must be preserved");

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

		// h. Length-mutating call (__array_push_i32) in a non-home branch block must be preserved.
		b = new IrBuilder();
		var pushCond = b.argument("cond", Bool);
		var pushArr = b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		var pushThen = b.createBlock(), pushDone = b.createBlock();
		b.branch(pushCond, pushThen, pushDone);
		b.select(pushThen);
		b.call("__array_push_i32", [pushArr, b.constInt(5)], I32);
		b.jump(pushDone);
		b.select(pushDone);
		b.returnValue(b.arrayGet(pushArr, b.constInt(0), I32));
		var fPush = b.finish("arrPushBranch", I32, Ordinary);
		expect(runPass(fPush, false) == fPush, "array pushed in non-home block must be preserved");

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

	static function testNullComparisonAndCastAliases():Void {
		// 1. Fresh NewObject / MakeEnum / __array_alloc compared against ConstNull -> folded to false.
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var obj = b.newObject("Pair");
		b.fieldSet(obj, "x", a);
		var isNullLeft = b.equal(obj, b.constNull(Obj(SymbolTable.intern("Pair"))));
		var isNullRight = b.equal(b.constNull(Obj(SymbolTable.intern("Pair"))), obj);
		var midBlk = b.createBlock(), thenBlk = b.createBlock(), elseBlk = b.createBlock();
		b.branch(isNullLeft, thenBlk, midBlk);
		b.select(midBlk);
		b.branch(isNullRight, thenBlk, elseBlk);
		b.select(thenBlk);
		b.returnValue(b.constInt(-1));
		b.select(elseBlk);
		b.returnValue(b.fieldGet(obj, "x", I32));
		var fnObjNull = b.finish("objNullCmp", I32, Ordinary);

		var outObjNull = runPass(fnObjNull, false);
		expect(IrRows.count(outObjNull, IrOpcode.NewObject) == 0, "null-compared NewObject should be eliminated");
		expect(IrRows.count(outObjNull, IrOpcode.Equal) == 0, "Equal(NewObject, ConstNull) should be folded");

		var eb = new IrBuilder();
		var ev = eb.makeEnum("Opt", 1, [eb.argument("x", I32), eb.constInt(2)]);
		var enumIsNull = eb.equal(ev, eb.constNull(Enum(SymbolTable.intern("Opt"))));
		var et = eb.createBlock(), ef = eb.createBlock();
		eb.branch(enumIsNull, et, ef);
		eb.select(et);
		eb.returnValue(eb.constInt(-1));
		eb.select(ef);
		eb.returnValue(eb.add(eb.enumField(ev, 1, 0, I32), eb.enumField(ev, 1, 1, I32)));
		var fnEnumNull = eb.finish("enumNullCmp", I32, Ordinary);

		var outEnumNull = runPass(fnEnumNull, false);
		expect(IrRows.count(outEnumNull, IrOpcode.MakeEnum) == 0, "null-compared MakeEnum should be eliminated");
		expect(IrRows.count(outEnumNull, IrOpcode.Equal) == 0, "Equal(MakeEnum, ConstNull) should be folded");

		var ab = new IrBuilder();
		var arr = ab.call("__array_alloc_i32", [ab.constInt(1)], Array(I32));
		ab.arraySet(arr, ab.constInt(0), ab.argument("v", I32));
		var arrIsNull = ab.equal(ab.constNull(Array(I32)), arr);
		var at = ab.createBlock(), af = ab.createBlock();
		ab.branch(arrIsNull, at, af);
		ab.select(at);
		ab.returnValue(ab.constInt(-1));
		ab.select(af);
		ab.returnValue(ab.arrayGet(arr, ab.constInt(0), I32));
		var fnArrNull = ab.finish("arrNullCmp", I32, Ordinary);

		var outArrNull = runPass(fnArrNull, false);
		expect(IrRows.count(outArrNull, IrOpcode.Call) == 0, "null-compared array alloc should be eliminated");
		expect(IrRows.count(outArrNull, IrOpcode.Equal) == 0, "Equal(Array, ConstNull) should be folded");

		// 2. Transparent Upcast and same-class ExactCast on NewObject.
		var ub = new IrBuilder();
		var sub = ub.newObject("SubPair");
		var asBase = ub.upcast(sub, Obj(SymbolTable.intern("Pair")));
		ub.fieldSet(asBase, "x", ub.argument("x", I32));
		var backToSub = ub.exactCast(asBase, Obj(SymbolTable.intern("SubPair")));
		ub.fieldSet(backToSub, "z", ub.argument("z", I32));
		ub.returnValue(ub.add(ub.fieldGet(asBase, "x", I32), ub.fieldGet(backToSub, "z", I32)));
		var fnCast = ub.finish("upcastExact", I32, Ordinary);

		var outCast = runPass(fnCast, false);
		expect(IrRows.count(outCast, IrOpcode.NewObject) == 0, "upcasted NewObject should be eliminated");
		expect(IrRows.count(outCast, IrOpcode.Upcast) == 0, "Upcast on eliminated object should be removed");
		expect(IrRows.count(outCast, IrOpcode.ExactCast) == 0, "ExactCast on eliminated object should be removed");

		var program = makeProgram([outObjNull, outEnumNull, outArrNull, outCast]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("objNullCmp", [42]) == 42, "objNullCmp result mismatch");
		expect(interp.run("enumNullCmp", [40]) == 42, "enumNullCmp result mismatch");
		expect(interp.run("arrNullCmp", [99]) == 99, "arrNullCmp result mismatch");
		expect(interp.run("upcastExact", [12, 30]) == 42, "upcastExact result mismatch");

		// Escaping Upcast counterexample: upcasted object returned must be preserved.
		var eb2 = new IrBuilder();
		var escSub = eb2.newObject("SubPair");
		eb2.returnValue(eb2.upcast(escSub, Obj(SymbolTable.intern("Pair"))));
		var fnEscUpcast = eb2.finish("escUpcast", Obj(SymbolTable.intern("Pair")), Ordinary);
		expect(runPass(fnEscUpcast, false) == fnEscUpcast, "returned upcasted object must be preserved");
	}

	static function testTemporaryIterators():Void {
		var program = Frontend.compile("function main():Int { "
			+ "var first = [10, 11].iterator().next(); "
			+ "var it = [15, 17, 19].iterator(); "
			+ "return first + it.next() + it.next(); }");
		for (fn in program.functions)
			if (fn.name == "Main.main") {
				var out = runPass(fn, false);
				expect(IrRows.count(out, IrOpcode.IteratorNew) == 0, "temporary iterators should not allocate");
				expect(IrRows.count(out, IrOpcode.ArrayGet) == 0,
					"straight-line iterator reads should use scalar slots");
				expect(IrRows.count(out, IrOpcode.Call, (body, row) -> StringTools.startsWith(body.symbol(row).name,
					"__array_alloc_")) == 0, "temporary arrays should not allocate");
				program.functions = [for (f in program.functions) f == fn ? out : f];
				IrVerifier.verify(program);
				expect(new IrInterpreter(program).run("Main.main") == 42, "iterator positions should advance");
				return;
			}
		throw "missing iterator test entry";
	}

	static function testFixedCountArrayPush():Void {
		// 1. Single-block [] + push + ArrayGet + ArraySize + push return value.
		var b = new IrBuilder();
		var a = b.argument("a", I32), c = b.argument("c", I32);
		var arr = b.call("__array_alloc_i32", [b.constInt(0)], Array(I32));
		var len1 = b.call("__array_push_i32", [arr, a], I32);
		var len2 = b.call("__array_push_i32", [arr, c], I32);
		var sz = b.arraySize(arr);
		var sum = b.add(b.add(b.arrayGet(arr, b.constInt(0), I32), b.arrayGet(arr, b.constInt(1), I32)),
			b.add(len1, b.add(len2, sz)));
		b.returnValue(sum);
		var fnSinglePush = b.finish("arrSinglePush", I32, Ordinary);

		var outSinglePush = runPass(fnSinglePush, false);
		expect(IrRows.count(outSinglePush, IrOpcode.Call) == 0, "single-block pushed array should be eliminated");
		expect(IrRows.count(outSinglePush, IrOpcode.ArrayGet) == 0, "pushed ArrayGet should be eliminated");
		expect(IrRows.count(outSinglePush, IrOpcode.ArraySize) == 0, "pushed ArraySize should be eliminated");

		// 2. Multi-block: home-block pushes + dominated branch reads and writes.
		var mb = new IrBuilder();
		var cond = mb.argument("cond", Bool);
		var marr = mb.call("__array_alloc_i32", [mb.constInt(0)], Array(I32));
		mb.call("__array_push_i32", [marr, mb.constInt(10)], I32);
		mb.call("__array_push_i32", [marr, mb.constInt(20)], I32);
		var left = mb.createBlock(), right = mb.createBlock(), merge = mb.createBlock();
		mb.branch(cond, left, right);
		mb.select(left);
		mb.arraySet(marr, mb.constInt(0), mb.constInt(30));
		mb.jump(merge);
		mb.select(right);
		mb.jump(merge);
		mb.select(merge);
		mb.returnValue(mb.add(mb.arrayGet(marr, mb.constInt(0), I32),
			mb.add(mb.arrayGet(marr, mb.constInt(1), I32), mb.arraySize(marr))));
		var fnMultiPush = mb.finish("arrMultiPush", I32, Ordinary);

		var outMultiPush = runPass(fnMultiPush, false);
		expect(IrRows.count(outMultiPush, IrOpcode.Call) == 0, "multi-block home-pushed array should be eliminated");
		expect(IrRows.count(outMultiPush, IrOpcode.ArrayGet) == 0, "multi-block ArrayGet should be eliminated");
		expect(IrRows.count(outMultiPush, IrOpcode.ArraySet) == 0, "multi-block ArraySet should be eliminated");
		expect(IrRows.count(outMultiPush, IrOpcode.ArraySize) == 0, "multi-block ArraySize should be eliminated");

		var program = makeProgram([outSinglePush, outMultiPush]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		// 10 + 27 + 1 + 2 + 2 = 42
		expect(interp.run("arrSinglePush", [10, 27]) == 42, "arrSinglePush result mismatch");
		// true: 30 + 20 + 2 = 52; false: 10 + 20 + 2 = 32
		expect(interp.run("arrMultiPush", [true]) == 52 && interp.run("arrMultiPush", [false]) == 32,
			"arrMultiPush result mismatch");

		// Counterexample: reading index 0 before pushing into empty array must be preserved!
		var oob = new IrBuilder();
		var oarr = oob.call("__array_alloc_i32", [oob.constInt(0)], Array(I32));
		var bad = oob.arrayGet(oarr, oob.constInt(0), I32);
		oob.call("__array_push_i32", [oarr, oob.constInt(5)], I32);
		oob.returnValue(bad);
		var fnBadOrder = oob.finish("arrPushBadOrder", I32, Ordinary);
		expect(runPass(fnBadOrder, false) == fnBadOrder, "read before push OOB must be preserved");

		// A push can create a high slot. Its value and the new length remain distinct.
		var big = new IrBuilder();
		var barr = big.call("__array_alloc_i32", [big.constInt(8)], Array(I32));
		big.call("__array_push_i32", [barr, big.constInt(9)], I32);
		big.returnValue(big.add(big.arraySize(barr), big.arrayGet(barr, big.constInt(8), I32)));
		var fnPushOver8 = big.finish("arrPushOver8", I32, Ordinary);
		var pushed = runPass(fnPushOver8, false);
		expect(IrRows.count(pushed, IrOpcode.Call) == 0, "push beyond eight elements should be eliminated");
		expect(new IrInterpreter(makeProgram([pushed])).run("arrPushOver8", []) == 18, "high slot after push");
	}

	static function testSparseArray():Void {
		var b = new IrBuilder(), cond = b.argument("cond", Bool);
		var array = b.call("__array_alloc_i32", [b.constInt(64)], Array(I32));
		b.arraySet(array, b.constInt(63), b.constInt(3));
		b.arraySet(array, b.constInt(0), b.constInt(100));
		var left = b.createBlock(), merge = b.createBlock();
		b.branch(cond, left, merge);
		b.select(left);
		b.arraySet(array, b.constInt(15), b.constInt(7));
		b.jump(merge);
		b.select(merge);
		var sum = b.add(b.arraySize(array), b.arrayGet(array, b.constInt(15), I32));
		for (_ in 0...10)
			sum = b.add(sum, b.arrayGet(array, b.constInt(63), I32));
		b.returnValue(sum);
		var result = runPass(b.finish("arrSparse", I32, Ordinary), false);
		expect(IrRows.count(result, IrOpcode.Call) == 0, "repeated reads share one slot");
		expect(IrRows.count(result, IrOpcode.Phi) == 1, "only the conditional write needs a phi");
		var program = makeProgram([result]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("arrSparse", [true]) == 101 && interp.run("arrSparse", [false]) == 94,
			"sparse slots preserve the length, branch update and default zero");
	}

	static function testLocalObjectPhiScalarization():Void {
		// 1. Null-check-only Phi: cond ? new Pair() : null; return p == null;
		var b1 = new IrBuilder();
		var c1 = b1.argument("cond", Bool);
		var t1 = b1.createBlock(), f1 = b1.createBlock(), m1 = b1.createBlock();
		b1.branch(c1, t1, f1);
		b1.select(t1);
		var o1 = b1.newObject("Pair");
		b1.fieldSet(o1, "x", b1.constInt(7));
		b1.jump(m1);
		b1.select(f1);
		var n1 = b1.constNull(Obj(SymbolTable.intern("Pair")));
		b1.jump(m1);
		b1.select(m1);
		var p1 = b1.phi(Obj(SymbolTable.intern("Pair")), [{block: t1.id, value: o1}, {block: f1.id, value: n1}]);
		b1.returnValue(b1.equal(p1, b1.constNull(Obj(SymbolTable.intern("Pair")))));
		var fnNullPhi = b1.finish("nullCheckPhi", Bool, Ordinary);

		var outNullPhi = runPass(fnNullPhi, false);
		expect(IrRows.count(outNullPhi, IrOpcode.NewObject) == 0, "null-check-only Phi NewObject should be eliminated");

		// 2. Two local NewObjects merged in Phi, read-only FieldGet:
		var b2 = new IrBuilder();
		var c2 = b2.argument("cond", Bool);
		var t2 = b2.createBlock(), f2 = b2.createBlock(), m2 = b2.createBlock();
		b2.branch(c2, t2, f2);
		b2.select(t2);
		var oa = b2.newObject("Pair");
		b2.fieldSet(oa, "x", b2.constInt(10));
		b2.fieldSet(oa, "y", b2.constInt(32));
		b2.jump(m2);
		b2.select(f2);
		var ob = b2.newObject("Pair");
		b2.fieldSet(ob, "x", b2.constInt(100));
		b2.jump(m2);
		b2.select(m2);
		var p2 = b2.phi(Obj(SymbolTable.intern("Pair")), [{block: t2.id, value: oa}, {block: f2.id, value: ob}]);
		b2.returnValue(b2.add(b2.fieldGet(p2, "x", I32), b2.fieldGet(p2, "y", I32)));
		var fnTwoObjPhi = b2.finish("twoObjPhi", I32, Ordinary);

		var outTwoObjPhi = runPass(fnTwoObjPhi, false);
		expect(IrRows.count(outTwoObjPhi, IrOpcode.NewObject) == 0,
			"both NewObjects in read-only Phi should be eliminated");
		expect(IrRows.count(outTwoObjPhi, IrOpcode.FieldGet) == 0, "FieldGet on scalarized Phi should be eliminated");

		// 3. Guarded nullable Phi: cond ? new Pair(42) : null; if (p != null) return p.x; else return -1;
		var b3 = new IrBuilder();
		var c3 = b3.argument("cond", Bool);
		var t3 = b3.createBlock(), f3 = b3.createBlock(), m3 = b3.createBlock();
		var useBlk = b3.createBlock(), nullBlk = b3.createBlock();
		b3.branch(c3, t3, f3);
		b3.select(t3);
		var o3 = b3.newObject("Pair");
		b3.fieldSet(o3, "x", b3.constInt(42));
		b3.jump(m3);
		b3.select(f3);
		var n3 = b3.constNull(Obj(SymbolTable.intern("Pair")));
		b3.jump(m3);
		b3.select(m3);
		var p3 = b3.phi(Obj(SymbolTable.intern("Pair")), [{block: t3.id, value: o3}, {block: f3.id, value: n3}]);
		b3.branch(b3.equal(p3, b3.constNull(Obj(SymbolTable.intern("Pair")))), nullBlk, useBlk);
		b3.select(useBlk);
		b3.call(IrReceiverCheck.NAME, [p3], Void);
		b3.returnValue(b3.fieldGet(p3, "x", I32));
		b3.select(nullBlk);
		b3.returnValue(b3.constInt(-1));
		var fnGuardedPhi = b3.finish("guardedObjPhi", I32, Ordinary);

		var outGuardedPhi = runPass(fnGuardedPhi, false);
		expect(IrRows.count(outGuardedPhi, IrOpcode.NewObject) == 0,
			"guarded nullable Phi NewObject should be eliminated");
		expect(IrRows.count(outGuardedPhi, IrOpcode.FieldGet) == 0, "guarded Phi FieldGet should be eliminated");

		var program = makeProgram([outNullPhi, outTwoObjPhi, outGuardedPhi]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("nullCheckPhi", [true]) == false && interp.run("nullCheckPhi", [false]) == true,
			"nullCheckPhi result mismatch");
		expect(interp.run("twoObjPhi", [true]) == 42 && interp.run("twoObjPhi", [false]) == 100,
			"twoObjPhi result mismatch");
		expect(interp.run("guardedObjPhi", [true]) == 42 && interp.run("guardedObjPhi", [false]) == -1,
			"guardedObjPhi result mismatch");

		// Counterexample: UNGUARDED FieldGet on Phi(NewObject, ConstNull) must be preserved!
		var b4 = new IrBuilder();
		var c4 = b4.argument("cond", Bool);
		var t4 = b4.createBlock(), f4 = b4.createBlock(), m4 = b4.createBlock();
		b4.branch(c4, t4, f4);
		b4.select(t4);
		var o4 = b4.newObject("Pair");
		b4.fieldSet(o4, "x", b4.constInt(5));
		b4.jump(m4);
		b4.select(f4);
		var n4 = b4.constNull(Obj(SymbolTable.intern("Pair")));
		b4.jump(m4);
		b4.select(m4);
		var p4 = b4.phi(Obj(SymbolTable.intern("Pair")), [{block: t4.id, value: o4}, {block: f4.id, value: n4}]);
		b4.returnValue(b4.fieldGet(p4, "x", I32));
		var fnUnguarded = b4.finish("unguardedObjPhi", I32, Ordinary);
		expect(runPass(fnUnguarded, false) == fnUnguarded,
			"unguarded FieldGet on nullable Phi must be preserved");
	}

	/** A `Pair` made with its two fields set, as a loop's or a branch's literal is. */
	static function pairOf(b:IrBuilder, x:IrValue, y:IrValue, type:String = "Pair"):IrValue {
		var made = b.newObject(type);
		b.fieldSet(made, "x", x);
		b.fieldSet(made, "y", y);
		return made;
	}

	/**
	 * Object phi webs (`IrExactValues`): phis that merge only allocations of one class and each other, read only for fields,
	 * become a phi per field, and their allocations then go. A web written through, one whose allocation is used past its own
	 * block, one merging another value, or one merging two classes keeps its objects.
	 */
	static function testObjectPhiWebs():Void {
		// 1. A loop's phi of the pair made before it and the one its body makes: (x, y) = (x + y, i + 1) n times.
		var b = new IrBuilder(), n = b.argument("n", I32), entry = b.currentBlock();
		var header = b.createBlock(), body = b.createBlock(), exit = b.createBlock();
		var start = pairOf(b, b.constInt(0), b.constInt(1));
		var counts:Array<IrPhiInput> = [{block: entry.id, value: b.constInt(0)}],
			pairs:Array<IrPhiInput> = [{block: entry.id, value: start}];
		b.jump(header);
		b.select(header);
		var counted = b.phi(I32, counts), current = b.phi(Obj(SymbolTable.intern("Pair")), pairs);
		b.branch(b.less(counted, n), body, exit);
		b.select(body);
		b.call(IrReceiverCheck.NAME, [current], Void);
		var step = b.add(counted, b.constInt(1));
		var next = pairOf(b, b.add(b.fieldGet(current, "x", I32), b.fieldGet(current, "y", I32)), step);
		counts.push({block: body.id, value: step});
		pairs.push({block: body.id, value: next});
		b.jump(header);
		b.select(exit);
		var missing = b.createBlock(), present = b.createBlock();
		b.branch(b.equal(current, b.constNull(Obj(SymbolTable.intern("Pair")))), missing, present);
		b.select(missing);
		b.returnValue(b.constInt(-1));
		b.select(present);
		b.returnValue(b.fieldGet(current, "x", I32));
		var loop = runPass(b.finish("pairLoop", I32, Ordinary), false);
		for (opcode in [IrOpcode.NewObject, IrOpcode.FieldGet, IrOpcode.FieldSet, IrOpcode.Call])
			expect(IrRows.count(loop, opcode) == 0, 'a loop\'s read-only pair web keeps no ${opcode.name()} row');

		// 2. A web of two phis: a diamond's phi merged again with a third pair, read through both.
		var b2 = new IrBuilder(), c1 = b2.argument("c1", Bool), c2 = b2.argument("c2", Bool);
		var left = b2.createBlock(),
			right = b2.createBlock(),
			join = b2.createBlock(),
			third = b2.createBlock(),
			end = b2.createBlock();
		b2.branch(c1, left, right);
		b2.select(left);
		var a = pairOf(b2, b2.constInt(1), b2.constInt(2));
		b2.jump(join);
		b2.select(right);
		var c = pairOf(b2, b2.constInt(10), b2.constInt(20));
		b2.jump(join);
		b2.select(join);
		var inner = b2.phi(Obj(SymbolTable.intern("Pair")), [{block: left.id, value: a}, {block: right.id, value: c}]);
		var firstX = b2.fieldGet(inner, "x", I32);
		b2.branch(c2, third, end);
		b2.select(third);
		var d = pairOf(b2, b2.constInt(100), b2.constInt(200));
		b2.jump(end);
		b2.select(end);
		var outer = b2.phi(Obj(SymbolTable.intern("Pair")), [
			{block: join.id, value: inner},
			{block: third.id, value: d}
		]);
		b2.returnValue(b2.add(firstX, b2.fieldGet(outer, "y", I32)));
		var nested = runPass(b2.finish("pairWeb", I32, Ordinary), false);
		expect(IrRows.count(nested, IrOpcode.NewObject) == 0, "a web of two pair phis loses its three pairs");
		expect(IrRows.count(nested, IrOpcode.FieldGet) == 0, "a web of two pair phis is read through field phis");

		var program = makeProgram([loop, nested]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		// (0, 1), then (x + y, i + 1) five times: (1, 1), (2, 2), (4, 3), (7, 4), (11, 5).
		expect(interp.run("pairLoop", [5]) == 11, "the scalarized pair loop computes the same");
		expect(interp.run("pairLoop", [0]) == 0, "the scalarized pair loop reads the first pair when it never runs");
		expect(interp.run("pairWeb", [true, false]) == 3 && interp.run("pairWeb", [false, false]) == 30
			&& interp.run("pairWeb", [true, true]) == 201 && interp.run("pairWeb", [false, true]) == 210,
			"the scalarized pair web reads each pair's fields");

		// 3. Written through the phi: the pairs alias it, so they stay.
		var written = diamondWeb("writtenWeb", (b, merged, first) -> {
			b.fieldSet(merged, "x", b.constInt(5));
			return b.add(b.fieldGet(merged, "x", I32), b.fieldGet(merged, "y", I32));
		});
		// 4. A pair read again after the join through its own value, which the web's phi would not carry.
		var reused = diamondWeb("reusedLeaf", (b, merged, first) -> b.add(b.fieldGet(merged, "x", I32),
			b.fieldGet(first, "y", I32)), true);
		// 5. A phi merging a pair with an argument, and one merging two classes, are not exact.
		var b5 = new IrBuilder(),
			c5 = b5.argument("cond", Bool),
			given = b5.argument("given", Obj(SymbolTable.intern("Pair")));
		var made5 = b5.createBlock(), passed5 = b5.createBlock(), merge5 = b5.createBlock();
		b5.branch(c5, made5, passed5);
		b5.select(made5);
		var own = pairOf(b5, b5.constInt(3), b5.constInt(4));
		b5.jump(merge5);
		b5.select(passed5);
		b5.jump(merge5);
		b5.select(merge5);
		var mixed = b5.phi(Obj(SymbolTable.intern("Pair")), [
			{block: made5.id, value: own},
			{block: passed5.id, value: given}
		]);
		b5.returnValue(b5.fieldGet(mixed, "x", I32));
		var mixedFn = b5.finish("mixedWeb", I32, Ordinary);
		var b6 = new IrBuilder(), c6 = b6.argument("cond", Bool);
		var sub6 = b6.createBlock(), base6 = b6.createBlock(), merge6 = b6.createBlock();
		b6.branch(c6, sub6, base6);
		b6.select(sub6);
		var sub = b6.upcast(pairOf(b6, b6.constInt(7), b6.constInt(8), "SubPair"), Obj(SymbolTable.intern("Pair")));
		b6.jump(merge6);
		b6.select(base6);
		var base = pairOf(b6, b6.constInt(9), b6.constInt(10));
		b6.jump(merge6);
		b6.select(merge6);
		var classes = b6.phi(Obj(SymbolTable.intern("Pair")), [
			{block: sub6.id, value: sub},
			{block: base6.id, value: base}
		]);
		b6.returnValue(b6.fieldGet(classes, "x", I32));
		var classesFn = b6.finish("twoClassWeb", I32, Ordinary);
		for (fn in [written, reused, mixedFn, classesFn])
			expect(runPass(fn, false) == fn, 'the pairs of ${fn.name} stay');
		var kept = makeProgram([written, reused, classesFn]);
		IrVerifier.verify(kept);
		var keptInterp = new IrInterpreter(kept);
		expect(keptInterp.run("writtenWeb", [true]) == 7 && keptInterp.run("writtenWeb", [false]) == 25,
			"a pair web written through keeps its result");
		expect(keptInterp.run("reusedLeaf", [true]) == 3 && keptInterp.run("reusedLeaf", [false]) == 22,
			"a pair read again after the join keeps its result");
		expect(keptInterp.run("twoClassWeb", [true]) == 7, "a web of two classes keeps its result");
	}

	/**
	 * `var first = new Pair(1, 2); var merged = cond ? first : new Pair(20, 20)` (with `firstBeforeBranch`, made before the
	 * branch; else in the left branch), then `read(b, merged, first)` returned.
	 */
	static function diamondWeb(name:String, read:(IrBuilder, IrValue, IrValue) -> IrValue,
			firstBeforeBranch:Bool = false):IrFunction {
		var b = new IrBuilder(), cond = b.argument("cond", Bool);
		var left = b.createBlock(), right = b.createBlock(), merge = b.createBlock();
		var first = firstBeforeBranch ? pairOf(b, b.constInt(1), b.constInt(2)) : null;
		b.branch(cond, left, right);
		b.select(left);
		if (first == null)
			first = pairOf(b, b.constInt(1), b.constInt(2));
		var leftValue:IrValue = first;
		b.jump(merge);
		b.select(right);
		var second = pairOf(b, b.constInt(20), b.constInt(20));
		b.jump(merge);
		b.select(merge);
		var merged = b.phi(Obj(SymbolTable.intern("Pair")), [
			{block: left.id, value: leftValue},
			{block: right.id, value: second}
		]);
		b.returnValue(read(b, merged, leftValue));
		return b.finish(name, I32, Ordinary);
	}

	/** `cond ? Some(a, c) : None`, merged in a phi and matched: the web's two `MakeEnum`s become scalar phis. */
	static function enumDiamond(name:String, read:(IrBuilder, IrValue) -> IrValue, result:IrType = I32):IrFunction {
		var b = new IrBuilder();
		var cond = b.argument("cond", Bool), a = b.argument("a", I32), c = b.argument("c", I32);
		var some = b.createBlock(), none = b.createBlock(), merge = b.createBlock();
		b.branch(cond, some, none);
		b.select(some);
		var made = b.makeEnum("Opt", 1, [a, c]);
		b.jump(merge);
		b.select(none);
		var empty = b.makeEnum("Opt", 0, []);
		b.jump(merge);
		b.select(merge);
		var merged = b.phi(Enum(SymbolTable.intern("Opt")), [
			{block: some.id, value: made},
			{block: none.id, value: empty}
		]);
		b.returnValue(read(b, merged));
		return b.finish(name, result, Ordinary);
	}

	/** `switch e { case Some(x, y): x + y; case None: -1 }`, with each payload read only under its constructor. */
	static function matchOpt(b:IrBuilder, e:IrValue):IrValue {
		var someBlock = b.createBlock(), noneBlock = b.createBlock();
		b.switchOn(b.enumIndex(e), [noneBlock, someBlock], noneBlock);
		b.select(someBlock);
		b.returnValue(b.add(b.enumField(e, 1, 0, I32), b.enumField(e, 1, 1, I32)));
		b.select(noneBlock);
		return b.constInt(-1);
	}

	static function testEnumPhiWebs():Void {
		// 1. Diamond web read through a switch.
		var outDiamond = runPass(enumDiamond("enumWebDiamond", matchOpt), false);
		expect(IrRows.count(outDiamond, IrOpcode.MakeEnum) == 0, "enum phi web MakeEnums should be eliminated");
		expect(IrRows.count(outDiamond, IrOpcode.EnumIndex) == 0, "web EnumIndex should become a scalar phi");
		expect(IrRows.count(outDiamond, IrOpcode.EnumField) == 0, "web EnumField should become scalar phis");

		// 2. Chained phis (phi of a phi) plus a null comparison, which is always false on a web.
		var cb = new IrBuilder();
		var c1 = cb.argument("first", Bool), c2 = cb.argument("second", Bool), v = cb.argument("v", I32);
		var inner = cb.createBlock(),
			innerA = cb.createBlock(),
			innerB = cb.createBlock(),
			innerMerge = cb.createBlock(),
			outerB = cb.createBlock(),
			merge = cb.createBlock();
		cb.branch(c1, inner, outerB);
		cb.select(inner);
		cb.branch(c2, innerA, innerB);
		cb.select(innerA);
		var ea = cb.makeEnum("Opt", 1, [v, cb.constInt(1)]);
		cb.jump(innerMerge);
		cb.select(innerB);
		var eb = cb.makeEnum("Opt", 1, [cb.constInt(100), v]);
		cb.jump(innerMerge);
		cb.select(innerMerge);
		var innerPhi = cb.phi(Enum(SymbolTable.intern("Opt")), [
			{block: innerA.id, value: ea},
			{block: innerB.id, value: eb}
		]);
		cb.jump(merge);
		cb.select(outerB);
		var ec = cb.makeEnum("Opt", 0, []);
		cb.jump(merge);
		cb.select(merge);
		var outerPhi = cb.phi(Enum(SymbolTable.intern("Opt")), [
			{block: innerMerge.id, value: innerPhi},
			{block: outerB.id, value: ec}
		]);
		var isNull = cb.equal(outerPhi, cb.constNull(Enum(SymbolTable.intern("Opt"))));
		var nullBlock = cb.createBlock(), readBlock = cb.createBlock();
		cb.branch(isNull, nullBlock, readBlock);
		cb.select(nullBlock);
		cb.returnValue(cb.constInt(-1000));
		cb.select(readBlock);
		cb.returnValue(matchOpt(cb, outerPhi));
		var outChain = runPass(cb.finish("enumWebChain", I32, Ordinary), false);
		expect(IrRows.count(outChain, IrOpcode.MakeEnum) == 0, "chained enum phi web should be eliminated");

		// 3. Loop-carried web: `var s = None; for (i in 0...n) if (i == k) s = Some(i, i * 2); match s`.
		var lb = new IrBuilder();
		var n = lb.argument("n", I32), k = lb.argument("k", I32);
		var start = lb.makeEnum("Opt", 0, []), zero = lb.constInt(0);
		var entry = lb.currentBlock(),
			header = lb.createBlock(),
			loopBody = lb.createBlock(),
			hit = lb.createBlock(),
			latch = lb.createBlock(),
			exit = lb.createBlock();
		lb.jump(header);
		lb.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}],
			sInputs:Array<IrPhiInput> = [{block: entry.id, value: start}];
		var i = lb.phi(I32, iInputs), s = lb.phi(Enum(SymbolTable.intern("Opt")), sInputs);
		lb.branch(lb.less(i, n), loopBody, exit);
		lb.select(loopBody);
		lb.branch(lb.equal(i, k), hit, latch);
		lb.select(hit);
		var found = lb.makeEnum("Opt", 1, [i, lb.add(i, i)]);
		lb.jump(latch);
		lb.select(latch);
		var carried = lb.phi(Enum(SymbolTable.intern("Opt")), [
			{block: loopBody.id, value: s},
			{block: hit.id, value: found}
		]);
		var nextI = lb.add(i, lb.constInt(1));
		iInputs.push({block: latch.id, value: nextI});
		sInputs.push({block: latch.id, value: carried});
		lb.jump(header);
		lb.select(exit);
		lb.returnValue(matchOpt(lb, s));
		var outLoop = runPass(lb.finish("enumWebLoop", I32, Ordinary), false);
		expect(IrRows.count(outLoop, IrOpcode.MakeEnum) == 0, "loop-carried enum phi web should be eliminated");

		// 4. An object payload: the `Empty` input feeds the slot `Wrap.0` a null, read only under `Wrap`.
		var ob = new IrBuilder();
		var pick = ob.argument("pick", Bool), x = ob.argument("x", I32);
		var pair = ob.newObject("Pair");
		ob.fieldSet(pair, "x", x);
		var wrapBlock = ob.createBlock(), emptyBlock = ob.createBlock(), joined = ob.createBlock();
		ob.branch(pick, wrapBlock, emptyBlock);
		ob.select(wrapBlock);
		var wrapped = ob.makeEnum("BoxOpt", 1, [pair]);
		ob.jump(joined);
		ob.select(emptyBlock);
		var emptied = ob.makeEnum("BoxOpt", 0, []);
		ob.jump(joined);
		ob.select(joined);
		var box = ob.phi(Enum(SymbolTable.intern("BoxOpt")),
			[{block: wrapBlock.id, value: wrapped}, {block: emptyBlock.id, value: emptied}]);
		var hasPair = ob.createBlock(), noPair = ob.createBlock();
		ob.switchOn(ob.enumIndex(box), [noPair, hasPair], noPair);
		ob.select(hasPair);
		ob.returnValue(ob.fieldGet(ob.enumField(box, 1, 0, Obj(SymbolTable.intern("Pair"))), "x", I32));
		ob.select(noPair);
		ob.returnValue(ob.constInt(-1));
		var outObject = runPass(ob.finish("enumWebObject", I32, Ordinary), false);
		expect(IrRows.count(outObject, IrOpcode.MakeEnum) == 0, "enum web with an object payload should be eliminated");

		var program = makeProgram([outDiamond, outChain, outLoop, outObject]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("enumWebDiamond", [true, 20, 22]) == 42
			&& interp.run("enumWebDiamond", [false, 20, 22]) == -1,
			"enum web diamond result mismatch");
		expect(interp.run("enumWebChain", [true, true, 7]) == 8 && interp.run("enumWebChain", [true, false, 7]) == 107
			&& interp.run("enumWebChain", [false, true, 7]) == -1,
			"enum web chain result mismatch");
		expect(interp.run("enumWebLoop", [10, 4]) == 12 && interp.run("enumWebLoop", [3, 5]) == -1,
			"enum web loop result mismatch");
		expect(interp.run("enumWebObject", [true, 42]) == 42 && interp.run("enumWebObject", [false, 42]) == -1,
			"enum web object payload result mismatch");
	}

	static function testEnumPhiWebsPreserved():Void {
		// 1. A phi that also merges an argument is open: its allocation stays.
		var b = new IrBuilder();
		var cond = b.argument("cond", Bool), given = b.argument("given", Enum(SymbolTable.intern("Opt")));
		var l = b.createBlock(), r = b.createBlock(), m = b.createBlock();
		b.branch(cond, l, r);
		b.select(l);
		var made = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.jump(m);
		b.select(r);
		b.jump(m);
		b.select(m);
		var merged = b.phi(Enum(SymbolTable.intern("Opt")), [{block: l.id, value: made}, {block: r.id, value: given}]);
		b.returnValue(matchOpt(b, merged));
		var fOpen = b.finish("enumWebOpen", I32, Ordinary);
		expect(runPass(fOpen, false) == fOpen, "enum phi merging an argument must be preserved");

		// 2. A null input: reading the tag of null throws, so the web is left whole.
		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		l = b.createBlock();
		r = b.createBlock();
		m = b.createBlock();
		b.branch(cond, l, r);
		b.select(l);
		made = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.jump(m);
		b.select(r);
		var none = b.constNull(Enum(SymbolTable.intern("Opt")));
		b.jump(m);
		b.select(m);
		merged = b.phi(Enum(SymbolTable.intern("Opt")), [{block: l.id, value: made}, {block: r.id, value: none}]);
		b.returnValue(matchOpt(b, merged));
		var outNull = runPass(b.finish("enumWebNull", I32, Ordinary), false);
		expect(IrRows.count(outNull, IrOpcode.MakeEnum) == 1, "enum web with a null input must be preserved");

		// 3. A web phi that escapes (returned) keeps every allocation of its web.
		var fReturned = enumDiamond("enumWebReturned", (b, e) -> e, Enum(SymbolTable.intern("Opt")));
		var outReturned = runPass(fReturned, false);
		expect(IrRows.count(outReturned, IrOpcode.MakeEnum) == 2, "returned enum phi web must be preserved");

		// 4. A web input that also escapes on its own (stored in an array) keeps the whole web.
		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		var sink = b.argument("sink", Array(Enum(SymbolTable.intern("Opt"))));
		l = b.createBlock();
		r = b.createBlock();
		m = b.createBlock();
		b.branch(cond, l, r);
		b.select(l);
		made = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.arraySet(sink, b.constInt(0), made);
		b.jump(m);
		b.select(r);
		var other = b.makeEnum("Opt", 0, []);
		b.jump(m);
		b.select(m);
		merged = b.phi(Enum(SymbolTable.intern("Opt")), [{block: l.id, value: made}, {block: r.id, value: other}]);
		b.returnValue(matchOpt(b, merged));
		var outStored = runPass(b.finish("enumWebStored", I32, Ordinary), false);
		expect(IrRows.count(outStored, IrOpcode.MakeEnum) == 2, "enum web with an escaping input must be preserved");
		expect(IrRows.count(outStored, IrOpcode.EnumField) == 2, "enum web with an escaping input keeps its reads");

		// 5. Passing the web value to a call escapes it.
		var fCall = enumDiamond("enumWebCall", (b, e) -> b.call("consume", [e], I32));
		expect(runPass(fCall, false) == fCall, "enum phi web passed to a call must be preserved");

		// 6. Development mode keeps a web whose phi a debug binding names; release mode prunes the binding.
		var db = new IrBuilder();
		cond = db.argument("cond", Bool);
		l = db.createBlock();
		r = db.createBlock();
		m = db.createBlock();
		db.branch(cond, l, r);
		db.select(l);
		made = db.makeEnum("Opt", 1, [db.constInt(20), db.constInt(22)]);
		db.jump(m);
		db.select(r);
		other = db.makeEnum("Opt", 0, []);
		db.jump(m);
		db.select(m);
		merged = db.phi(Enum(SymbolTable.intern("Opt")), [{block: l.id, value: made}, {block: r.id, value: other}]);
		db.returnValue(matchOpt(db, merged));
		var anchor = compiler.core.SourceAnchor.file("test.hx");
		var fBound = db.finish("enumWebBound", I32, Ordinary,
			[{identity: "e", name: "e", value: merged, anchor: anchor, scopeStart: 0, scopeEnd: 1}]);
		expect(runPass(fBound, true) == fBound, "dev mode must keep a debug-bound enum phi web");
		var outBound = runPass(fBound, false);
		expect(IrRows.count(outBound, IrOpcode.MakeEnum) == 0, "release mode must eliminate a debug-bound enum web");
		expect(outBound.encodedBody().bindingCount() == 0, "release mode must prune the folded phi's binding");

		// 7. A value-struct payload has no constant zero for the other constructor's input: the web is left whole.
		var vb = new IrBuilder();
		cond = vb.argument("cond", Bool);
		var vec = vb.argument("vec", Obj(SymbolTable.intern("Vec")));
		l = vb.createBlock();
		r = vb.createBlock();
		m = vb.createBlock();
		vb.branch(cond, l, r);
		vb.select(l);
		var someVec = vb.makeEnum("VecOpt", 1, [vec]);
		vb.jump(m);
		vb.select(r);
		var noVec = vb.makeEnum("VecOpt", 0, []);
		vb.jump(m);
		vb.select(m);
		var vecMerged = vb.phi(Enum(SymbolTable.intern("VecOpt")), [
			{block: l.id, value: someVec},
			{block: r.id, value: noVec}
		]);
		vb.returnValue(vb.enumField(vecMerged, 1, 0, Obj(SymbolTable.intern("Vec"))));
		var fVec = vb.finish("enumWebValueStruct", Obj(SymbolTable.intern("Vec")), Ordinary);
		expect(runPass(fVec, false) == fVec, "enum web with a value-struct payload must be preserved");

		var program = makeProgram([outNull, outReturned, outStored, outBound]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("enumWebNull", [true]) == 3, "enum web with a null input result mismatch");
		expect(interp.run("enumWebBound", [true]) == 42 && interp.run("enumWebBound", [false]) == -1,
			"release-mode enum web result mismatch");
	}

	static function testConditionalPublication():Void {
		var m = new IrBuilder();
		var receiver = m.argument("p", Obj(SymbolTable.intern("Pair")));
		m.fieldSet(receiver, "x", m.constInt(42));
		m.returnValue(m.constInt(0));
		var change = m.finish("change", I32, Ordinary);

		for (mode in ["join", "earlyReturn", "bothArms", "laterUse", "effectBeforeBranch"]) {
			var b = new IrBuilder();
			var flag = b.argument("flag", Bool);
			var point = b.newObject("Pair");
			b.fieldSet(point, "x", b.constInt(7));
			if (mode == "effectBeforeBranch")
				b.call("change", [point], I32);
			var publish = b.createBlock(), other = b.createBlock();
			b.branch(flag, publish, other);
			b.select(publish);
			b.call("change", [point], I32);
			if (mode == "earlyReturn" || mode == "bothArms")
				b.returnValue(b.constInt(42));
			else
				b.jump(other);
			b.select(other);
			if (mode == "bothArms")
				b.call("change", [point], I32);
			var x = b.fieldGet(point, "x", I32);
			if (mode == "laterUse")
				b.call("change", [point], I32);
			b.returnValue(x);
			var fn = b.finish(mode, I32, Ordinary);
			fn.freeze(new compiler.ir.IrBodyBuilder());
			expect(runPass(fn) == fn, "preserve allocation for debugging");
			var out = runPass(fn, false);
			if (mode != "join" && mode != "earlyReturn") {
				expect(out == fn, "unsafe conditional allocation in " + mode);
				continue;
			}
			var body = out.encodedBody();
			expect(IrRows.count(out, IrOpcode.NewObject) == 1 && body.opcode(body.firstRow(1)) == IrOpcode.NewObject,
				"only allocate in publishing arm of " + mode);
			expect(IrRows.count(out, IrOpcode.Phi) == (mode == "join" ? 1 : 0), "merge mutated field only at join");
			var program = makeProgram([out, change]);
			IrVerifier.verify(program);
			var interp = new IrInterpreter(program);
			expect(interp.run(mode, [false]) == 7 && interp.run(mode, [true]) == 42, "wrong field value in " + mode);
		}

		// Three guards share one join. Only the publishing edge can see the mutation in change().
		for (earlyUse in [false, true]) {
			var b = new IrBuilder();
			var enabled = b.argument("enabled", Bool), skip = b.argument("skip", Bool), save = b.argument("save", Bool);
			var point = b.newObject("Pair");
			b.fieldSet(point, "x", b.constInt(7));
			b.fieldSet(point, "y", b.constInt(2));
			var second = b.createBlock(), third = b.createBlock(), publish = b.createBlock(), join = b.createBlock();
			b.branch(enabled, second, join);
			b.select(second);
			if (earlyUse)
				b.call("change", [point], I32);
			b.branch(skip, join, third);
			b.select(third);
			b.branch(save, publish, join);
			b.select(publish);
			b.call("change", [point], I32);
			b.jump(join);
			b.select(join);
			b.returnValue(b.add(b.fieldGet(point, "x", I32), b.fieldGet(point, "y", I32)));
			var fn = b.finish("guarded", I32, Ordinary);
			fn.freeze(new compiler.ir.IrBodyBuilder());
			var out = runPass(fn, false), body = out.encodedBody();
			if (earlyUse)
				expect(out == fn, "do not move an allocation past a guard that publishes it");
			else {
				expect(IrRows.count(out, IrOpcode.NewObject) == 1
					&& body.opcode(body.firstRow(3)) == IrOpcode.NewObject,
					"allocate only after all guards pass");
				expect(IrRows.count(out, IrOpcode.Phi) == 2, "merge both fields across all incoming edges");
			}
			var program = makeProgram([out, change]);
			IrVerifier.verify(program);
			var interp = new IrInterpreter(program);
			for (on in [false, true])
				for (off in [false, true])
					for (keep in [false, true])
						expect(interp.run("guarded", [on, off, keep]) == (on && (earlyUse || !off && keep) ? 44 : 9),
							"guarded mutation must reach the join only when executed");
		}
	}

	/**
	 * Wave-3 `IrEscapeSroa`: ordinary heap objects holding `Abstract(_)` fields (such as `std.text.StringBuilder`'s
	 * `Abstract(hx_string_buffer)`) are scalar-replaced when non-escaping, default to `ConstNull` when read before
	 * initialization, and remain intact when escaping or mutated across an exception handler.
	 */
	static function testAbstractFieldSroa():Void {
		var absType = IrType.Abstract(SymbolTable.intern("hx_string_buffer"));
		var makeHelpers = () -> {
			var mk = new IrBuilder();
			mk.returnValue(mk.constNull(absType));
			var useH = new IrBuilder();
			useH.argument("h", absType);
			var n = useH.argument("n", I32);
			useH.returnValue(useH.add(n, useH.constInt(1)));
			var esc = new IrBuilder();
			var o = esc.argument("b", Obj(SymbolTable.intern("BufBox")));
			esc.returnValue(esc.fieldGet(o, "len", I32));
			return [
				mk.finish("mk_buf", absType, Ordinary),
				useH.finish("use_buf", I32, Ordinary),
				esc.finish("esc_buf", I32, Ordinary)
			];
		};

		// 1. Positive: non-escaping BufBox initialized in entry and read across loop (StringBuilder pattern).
		{
			var b = new IrBuilder(), n = b.argument("n", I32);
			var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
			var obj = b.newObject("BufBox");
			var h0 = b.call("mk_buf", [], absType);
			b.fieldSet(obj, "handle", h0);
			b.fieldSet(obj, "len", b.constInt(0));
			var zero = b.constInt(0), one = b.constInt(1);
			b.jump(header);
			b.select(header);
			var iIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, iIn);
			b.branch(b.less(i, n), step, exit);
			b.select(step);
			var curH = b.fieldGet(obj, "handle", absType);
			var curL = b.fieldGet(obj, "len", I32);
			var nextL = b.call("use_buf", [curH, curL], I32);
			b.fieldSet(obj, "len", nextL);
			iIn.push({block: step.id, value: b.add(i, one)});
			b.jump(header);
			b.select(exit);
			b.returnValue(b.fieldGet(obj, "len", I32));
			var fn = b.finish("buf_loop", I32, Ordinary);
			var out = runPass(fn);
			expect(IrRows.count(out, IrOpcode.NewObject) == 0,
				"non-escaping object with Abstract field should be scalar-replaced");
			var prog = makeProgram([out].concat(makeHelpers()));
			IrVerifier.verify(prog);
			expect(new IrInterpreter(prog).run("buf_loop", [4]) == 4, "buf_loop result mismatch");
		}

		// 2. Positive: uninitialized Abstract field on one diamond arm defaults to ConstNull + Phi.
		{
			var b = new IrBuilder(), flag = b.argument("flag", Bool);
			var thenB = b.createBlock(), joinB = b.createBlock();
			var obj = b.newObject("BufBox");
			b.branch(flag, thenB, joinB);
			b.select(thenB);
			b.fieldSet(obj, "handle", b.call("mk_buf", [], absType));
			b.jump(joinB);
			b.select(joinB);
			var h = b.fieldGet(obj, "handle", absType);
			b.returnValue(b.call("use_buf", [h, b.constInt(9)], I32));
			var fn = b.finish("buf_diamond", I32, Ordinary);
			var out = runPass(fn);
			expect(IrRows.count(out, IrOpcode.NewObject) == 0,
				"uninitialized Abstract field on one arm should scalar-replace with ConstNull default");
			expect(IrRows.count(out, IrOpcode.Phi) == 1, "expected Phi merging Abstract handle and ConstNull");
			var prog = makeProgram([out].concat(makeHelpers()));
			IrVerifier.verify(prog);
			expect(new IrInterpreter(prog).run("buf_diamond", [false]) == 10
				&& new IrInterpreter(prog).run("buf_diamond", [true]) == 10, "buf_diamond result mismatch");
		}

		// 3. Negative: escaping BufBox passed to opaque call must NOT be eliminated.
		{
			var b = new IrBuilder();
			var obj = b.newObject("BufBox");
			b.fieldSet(obj, "handle", b.call("mk_buf", [], absType));
			b.fieldSet(obj, "len", b.constInt(7));
			b.returnValue(b.call("esc_buf", [obj], I32));
			var fn = b.finish("buf_escape", I32, Ordinary);
			var out = runPass(fn);
			expect(IrRows.count(out, IrOpcode.NewObject) == 1, "escaping BufBox must NOT be eliminated");
			var prog = makeProgram([out].concat(makeHelpers()));
			IrVerifier.verify(prog);
			expect(new IrInterpreter(prog).run("buf_escape", []) == 7, "buf_escape result mismatch");
		}
	}

	/**
	 * Wave-3 `IrScalarReplacement`: a non-escaping `ValueInit` with nested value fields (like `LayoutStyle`)
	 * is heap-allocated if kept whole, so it is scalar-replaced even when it requires phis outside a loop
	 * (`forcePhis = false`), while escaping or handler-mutated nested values remain untouched.
	 */
	static function testNestedValueWithPhisOutsideLoop():Void {
		var objects = table();
		var styleType = IrType.Obj(SymbolTable.intern("NestedStyle"));
		var vecType = IrType.Obj(SymbolTable.intern("Vec"));

		// 1. Positive: non-escaping NestedStyle written across a non-loop diamond (LayoutStyle pattern).
		{
			var b = new IrBuilder(), flag = b.argument("flag", Bool), base = b.argument("base", I32);
			var armA = b.createBlock(), armB = b.createBlock(), join = b.createBlock();
			var st = b.valueInit("NestedStyle");
			var axis = b.fieldGet(st, "axis", vecType);
			b.fieldSet(axis, "x", base);
			b.branch(flag, armA, armB);
			b.select(armA);
			b.fieldSet(st, "flag", b.constBool(true));
			b.fieldSet(st, "extra", b.constInt(10));
			b.jump(join);
			b.select(armB);
			b.fieldSet(st, "flag", b.constBool(false));
			b.fieldSet(st, "extra", b.constInt(25));
			b.jump(join);
			b.select(join);
			var readAxis = b.fieldGet(st, "axis", vecType);
			var ax = b.fieldGet(readAxis, "x", I32);
			var ex = b.fieldGet(st, "extra", I32);
			b.returnValue(b.add(ax, ex));
			var fn = b.finish("nested_diamond", I32, Ordinary);
			var out = IrScalarReplacement.rewriteBody(fn, objects, new IrPassScratch(), false, false);
			expect(IrRows.count(out, IrOpcode.ValueInit) == 0,
				"nested value object with phis outside a loop must be scalar-replaced");
			var prog = makeProgram([out]);
			IrVerifier.verify(prog);
			var interp = new IrInterpreter(prog);
			expect(interp.run("nested_diamond", [true, 5]) == 15 && interp.run("nested_diamond", [false, 5]) == 30,
				"nested_diamond semantics mismatch");
		}

		// 2. Negative: escaping NestedStyle (returned) must NOT be replaced.
		{
			var b = new IrBuilder(), flag = b.argument("flag", Bool);
			var armA = b.createBlock(), armB = b.createBlock(), join = b.createBlock();
			var st = b.valueInit("NestedStyle");
			b.branch(flag, armA, armB);
			b.select(armA);
			b.fieldSet(st, "extra", b.constInt(1));
			b.jump(join);
			b.select(armB);
			b.fieldSet(st, "extra", b.constInt(2));
			b.jump(join);
			b.select(join);
			b.returnValue(st);
			var fn = b.finish("nested_escape", styleType, Ordinary);
			var out = IrScalarReplacement.rewriteBody(fn, objects, new IrPassScratch(), false, false);
			expect(IrRows.count(out, IrOpcode.ValueInit) == 1, "escaping NestedStyle must NOT be replaced");
			IrVerifier.verify(makeProgram([out]));
		}

		// 3. Negative: NestedStyle mutated across a BeginTry handler region must NOT be replaced.
		{
			var b = new IrBuilder();
			var tryB = b.createBlock(), catchB = b.createBlock(), after = b.createBlock();
			var st = b.valueInit("NestedStyle");
			b.fieldSet(st, "extra", b.constInt(3));
			b.beginTry(catchB, after);
			b.jump(tryB);
			b.select(tryB);
			b.fieldSet(st, "extra", b.constInt(9));
			b.endTry(catchB);
			b.jump(after);
			b.select(catchB);
			b.caught();
			b.jump(after);
			b.select(after);
			b.returnValue(b.fieldGet(st, "extra", I32));
			var fn = b.finish("nested_try", I32, Ordinary);
			var out = IrScalarReplacement.rewriteBody(fn, objects, new IrPassScratch(), false, false);
			expect(IrRows.count(out, IrOpcode.ValueInit) == 1,
				"NestedStyle mutated across a BeginTry region must NOT be replaced");
			IrVerifier.verify(makeProgram([out]));
		}
	}

	static function main():Void {
		testConditionalPublication();
		testSingleBlockObject();
		testInheritedFields();
		testMultiBlockDiamondAndLoop();
		testNonEscapingEnumAndCascade();
		testEscapingCasesPreserved();
		testReadAcrossHandler();
		testReleaseBindingPruning();
		testFixedSizeArraySroa();
		testSparseArray();
		testNullComparisonAndCastAliases();
		testTemporaryIterators();
		testFixedCountArrayPush();
		testLocalObjectPhiScalarization();
		testObjectPhiWebs();
		testEnumPhiWebs();
		testEnumPhiWebsPreserved();
		testAbstractFieldSroa();
		testNestedValueWithPhisOutsideLoop();
		Sys.println("PASS: IrEscapeSroa eliminates non-escaping objects/enums/arrays, prunes release bindings, and sinks conditional publications");
	}
}
