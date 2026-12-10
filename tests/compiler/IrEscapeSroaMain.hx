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
		program.functions = functions;
		if (statics != null)
			program.staticFields = statics;
		return program;
	}

	static function table():IrObjectTable
		return IrObjectTable.of([for (o in makeObjects()) o.name => o]);

	static function runPass(fn:IrFunction):IrFunction
		return IrEscapeSroa.rewriteBody(fn, table(), new IrPassScratch());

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

	static function main():Void {
		testSingleBlockObject();
		testInheritedFields();
		testMultiBlockDiamondAndLoop();
		testNonEscapingEnumAndCascade();
		testEscapingCasesPreserved();
		Sys.println("PASS: IrEscapeSroa eliminates non-escaping objects/enums and preserves all escaping cases");
	}
}
