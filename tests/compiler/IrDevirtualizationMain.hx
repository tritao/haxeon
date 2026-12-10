import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrSymbol;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.passes.objects.IrDevirtualization;
import compiler.ir.passes.objects.IrInterfaceDispatch;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

class IrDevirtualizationMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function makeObjects():Array<IrObject> {
		var leaf:IrObject = {
			name: "Leaf",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [
				{name: "get", functionName: IrSymbol.of("Leaf.get")},
				{name: "inc", functionName: IrSymbol.of("Leaf.inc")},
				{name: "selfCall", functionName: IrSymbol.of("Leaf.selfCall")}
			],
			fields: [{name: "v", type: I32}]
		};
		var base:IrObject = {
			name: "Base",
			base: null,
			isValue: false,
			interfaces: ["IGet"],
			methods: [
				{name: "shared", functionName: IrSymbol.of("Base.shared")},
				{name: "poly", functionName: IrSymbol.of("Base.poly")},
				{name: "get", functionName: IrSymbol.of("Base.get")}
			],
			fields: [{name: "v", type: I32}]
		};
		var sub:IrObject = {
			name: "Sub",
			base: "Base",
			isValue: false,
			interfaces: ["IGet"],
			methods: [
				{name: "poly", functionName: IrSymbol.of("Sub.poly")},
				{name: "get", functionName: IrSymbol.of("Sub.get")}
			],
			fields: []
		};
		var valObj:IrObject = {
			name: "ValPoint",
			base: null,
			isValue: true,
			interfaces: [],
			methods: [{name: "get", functionName: IrSymbol.of("ValPoint.get")}],
			fields: [{name: "x", type: I32}]
		};
		return [leaf, base, sub, valObj];
	}

	static function makeInterfaces():Array<IrInterface> {
		return [
			{
				name: "IGet",
				bases: [],
				methods: [{name: "get", arguments: [], result: I32}]
			}
		];
	}

	static function makeMethodFns():Array<IrFunction> {
		// Leaf.get(this: Obj(Leaf)): I32 -> this.v
		var b = new IrBuilder();
		var self = b.argument("this", Obj("Leaf"));
		b.returnValue(b.fieldGet(self, "v", I32));
		var leafGet = b.finish("Leaf.get", I32, Ordinary);

		// Leaf.inc(this: Obj(Leaf), d: I32): I32 -> this.v + d
		b = new IrBuilder();
		self = b.argument("this", Obj("Leaf"));
		var d = b.argument("d", I32);
		b.returnValue(b.add(b.fieldGet(self, "v", I32), d));
		var leafInc = b.finish("Leaf.inc", I32, Ordinary);

		// Leaf.selfCall(this: Obj(Leaf)): I32 -> this.get()
		b = new IrBuilder();
		self = b.argument("this", Obj("Leaf"));
		b.returnValue(b.methodCall(self, "get", [], I32));
		var leafSelf = b.finish("Leaf.selfCall", I32, Ordinary);

		// Base.shared(this: Obj(Base)): I32 -> this.v + 100
		b = new IrBuilder();
		self = b.argument("this", Obj("Base"));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(100)));
		var baseShared = b.finish("Base.shared", I32, Ordinary);

		// Base.poly(this: Obj(Base)): I32 -> this.v + 1
		b = new IrBuilder();
		self = b.argument("this", Obj("Base"));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(1)));
		var basePoly = b.finish("Base.poly", I32, Ordinary);

		// Base.get(this: Obj(Base)): I32 -> this.v + 10
		b = new IrBuilder();
		self = b.argument("this", Obj("Base"));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(10)));
		var baseGet = b.finish("Base.get", I32, Ordinary);

		// Sub.poly(this: Obj(Sub)): I32 -> this.v + 2
		b = new IrBuilder();
		self = b.argument("this", Obj("Sub"));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(2)));
		var subPoly = b.finish("Sub.poly", I32, Ordinary);

		// Sub.get(this: Obj(Sub)): I32 -> this.v + 20
		b = new IrBuilder();
		self = b.argument("this", Obj("Sub"));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(20)));
		var subGet = b.finish("Sub.get", I32, Ordinary);

		// ValPoint.get(this: Obj(ValPoint)): I32 -> this.x
		b = new IrBuilder();
		self = b.argument("this", Obj("ValPoint"));
		b.returnValue(b.fieldGet(self, "x", I32));
		var valGet = b.finish("ValPoint.get", I32, Ordinary);

		// Stub interface dispatch entry for IGet.get (for testing dispatch-entry devirtualization)
		var entryName = IrInterfaceDispatch.entryName("IGet", "get");
		b = new IrBuilder();
		var recv = b.argument("receiver", Virtual("IGet"));
		b.call(IrReceiverCheck.NAME, [recv], Void);
		b.returnValue(b.constInt(999));
		var ifaceEntry = b.finish(entryName, I32, Ordinary);

		return [
			leafGet,
			leafInc,
			leafSelf,
			baseShared,
			basePoly,
			baseGet,
			subPoly,
			subGet,
			valGet,
			ifaceEntry
		];
	}

	static function runEntry(program:IrProgram):Dynamic
		return new IrInterpreter(program).run(program.entryPoint);

	static function makeProgram(extraFns:Array<IrFunction>, entry:String = "main"):IrProgram {
		var program = new IrProgram(entry);
		program.objects = makeObjects();
		program.interfaces = makeInterfaces();
		program.functions = makeMethodFns().concat(extraFns);
		return program;
	}

	static function findFn(program:IrProgram, name:String):IrFunction {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		throw 'Function "$name" not found';
	}

	static function countOps(fn:IrFunction):{
		methodCalls:Int,
		directCalls:Int,
		receiverChecks:Int,
		callTargets:Array<String>
	} {
		var body = fn.encodedBody();
		var methodCalls = 0, directCalls = 0, receiverChecks = 0;
		var callTargets:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.MethodCall:
						methodCalls++;
					case IrOpcode.Call:
						var name = body.symbol(row).name;
						if (name == IrReceiverCheck.NAME)
							receiverChecks++;
						else {
							directCalls++;
							callTargets.push(name);
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return {
			methodCalls: methodCalls,
			directCalls: directCalls,
			receiverChecks: receiverChecks,
			callTargets: callTargets
		};
	}

	/** 1. Leaf class MethodCall on nullable parameter: devirtualized with $receiver:check, preserves NPE on null. */
	static function testMonomorphicWithNullCheck():Void {
		var b = new IrBuilder();
		var p = b.argument("p", Obj("Leaf"));
		b.returnValue(b.methodCall(p, "inc", [b.constInt(5)], I32));
		var callee = b.finish("callLeaf", I32, Ordinary);

		// Driver with non-null Leaf(v = 37)
		b = new IrBuilder();
		var obj = b.newObject("Leaf");
		b.fieldSet(obj, "v", b.constInt(37));
		b.returnValue(b.call("callLeaf", [obj], I32));
		var mainOk = b.finish("main", I32, Ordinary);

		var program = makeProgram([callee, mainOk]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "callLeaf"));
		expect(stats.methodCalls == 0, "expected 0 MethodCalls in callLeaf");
		expect(stats.directCalls == 1 && stats.callTargets[0] == "Leaf.inc", "expected direct Call to Leaf.inc");
		expect(stats.receiverChecks == 1, "expected 1 $receiver:check for nullable param");
		expect(runEntry(program) == 42, "expected callLeaf(Leaf(37)) == 42");

		// Now verify null receiver still throws Null access!
		b = new IrBuilder();
		b.returnValue(b.call("callLeaf", [b.constNull(Obj("Leaf"))], I32));
		var mainNull = b.finish("mainNull", I32, Ordinary);
		var nullProg = makeProgram([callee, mainNull], "mainNull");
		IrDevirtualization.runProgram(nullProg);
		IrVerifier.verify(nullProg);
		var threw = false;
		try {
			runEntry(nullProg);
		} catch (e:Dynamic) {
			threw = Std.string(e).indexOf("Null access") >= 0;
		}
		expect(threw, "expected devirtualized call on null receiver to throw Null access");
	}

	/** 2. Leaf class MethodCall on NewObject and on `this` inside a method: devirtualized with 0 $receiver:check. */
	static function testNonNullReceiversElideCheck():Void {
		var b = new IrBuilder();
		var obj = b.newObject("Leaf");
		b.fieldSet(obj, "v", b.constInt(19));
		var r1 = b.methodCall(obj, "get", [], I32);
		var r2 = b.methodCall(obj, "selfCall", [], I32);
		b.returnValue(b.add(r1, r2));
		var mainFn = b.finish("main", I32, Ordinary);

		var program = makeProgram([mainFn]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var mainStats = countOps(findFn(program, "main"));
		expect(mainStats.methodCalls == 0, "expected 0 MethodCalls in main");
		expect(mainStats.directCalls == 2, "expected 2 direct Calls in main");
		expect(mainStats.receiverChecks == 0, "expected 0 $receiver:check on NewObject");

		var selfStats = countOps(findFn(program, "Leaf.selfCall"));
		expect(selfStats.methodCalls == 0, "expected 0 MethodCalls in Leaf.selfCall");
		expect(selfStats.directCalls == 1 && selfStats.callTargets[0] == "Leaf.get",
			"expected direct Call to Leaf.get");
		expect(selfStats.receiverChecks == 0, "expected 0 $receiver:check on method receiver `this`");

		expect(runEntry(program) == 38, "expected 19 + 19 == 38");
	}

	/** 3. Double call on same nullable param: only 1 $receiver:check emitted (second elided by IrNonNullFacts). */
	static function testDoubleCallSingleCheck():Void {
		var b = new IrBuilder();
		var p = b.argument("p", Obj("Leaf"));
		var a = b.methodCall(p, "get", [], I32);
		var c = b.methodCall(p, "inc", [b.constInt(1)], I32);
		b.returnValue(b.add(a, c));
		var fn = b.finish("doubleCall", I32, Ordinary);

		b = new IrBuilder();
		var obj = b.newObject("Leaf");
		b.fieldSet(obj, "v", b.constInt(10));
		b.returnValue(b.call("doubleCall", [obj], I32));
		var mainFn = b.finish("main", I32, Ordinary);

		var program = makeProgram([fn, mainFn]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "doubleCall"));
		expect(stats.methodCalls == 0, "expected 0 MethodCalls in doubleCall");
		expect(stats.directCalls == 2, "expected 2 direct Calls in doubleCall");
		expect(stats.receiverChecks == 1, "expected only 1 $receiver:check for 2 calls on same receiver");
		expect(runEntry(program) == 21, "expected 10 + 11 == 21");
	}

	/** 4. Non-overridden base method devirtualized; polymorphic overridden method preserved. */
	static function testHierarchyMonomorphicVsPolymorphic():Void {
		var b = new IrBuilder();
		var p = b.argument("p", Obj("Base"));
		var s = b.methodCall(p, "shared", [], I32);
		var d = b.methodCall(p, "poly", [], I32);
		b.returnValue(b.add(s, d));
		var caller = b.finish("callBase", I32, Ordinary);

		b = new IrBuilder();
		var baseObj = b.newObject("Base");
		b.fieldSet(baseObj, "v", b.constInt(5));
		var subObj = b.newObject("Sub");
		b.fieldSet(subObj, "v", b.constInt(5));
		var subAsBase = b.upcast(subObj, Obj("Base"));
		var r1 = b.call("callBase", [baseObj], I32); // (5+100) + (5+1) = 111
		var r2 = b.call("callBase", [subAsBase], I32); // (5+100) + (5+2) = 112
		b.returnValue(b.add(r1, r2));
		var mainFn = b.finish("main", I32, Ordinary);

		var program = makeProgram([caller, mainFn]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "callBase"));
		expect(stats.methodCalls == 1, "expected polymorphic Base.poly to remain MethodCall");
		expect(stats.directCalls == 1 && stats.callTargets[0] == "Base.shared",
			"expected non-overridden Base.shared to devirtualize");
		expect(stats.receiverChecks == 1, "expected 1 $receiver:check for Base.shared");
		expect(runEntry(program) == 223, "expected 111 + 112 == 223");
	}

	/** 5. Exact receiver (NewObject / Upcast(NewObject)) devirtualizes even a polymorphic method! */
	static function testExactReceiverDevirtualizesPolymorphic():Void {
		var b = new IrBuilder();
		var baseObj = b.newObject("Base");
		b.fieldSet(baseObj, "v", b.constInt(10));
		var subObj = b.newObject("Sub");
		b.fieldSet(subObj, "v", b.constInt(10));
		var subUp = b.upcast(subObj, Obj("Base"));
		var r1 = b.methodCall(baseObj, "poly", [], I32); // Base.poly -> 11
		var r2 = b.methodCall(subUp, "poly", [], I32); // Sub.poly -> 12
		b.returnValue(b.add(r1, r2));
		var mainFn = b.finish("main", I32, Ordinary);

		var program = makeProgram([mainFn]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "main"));
		expect(stats.methodCalls == 0, "expected 0 MethodCalls for exact NewObject receivers");
		expect(stats.directCalls == 2, "expected 2 direct Calls");
		expect(stats.callTargets[0] == "Base.poly" && stats.callTargets[1] == "Sub.poly",
			'expected [Base.poly, Sub.poly], got ${stats.callTargets}');
		expect(stats.receiverChecks == 0, "expected 0 $receiver:check for NewObject receivers");
		expect(runEntry(program) == 23, "expected 11 + 12 == 23");
	}

	/** 6. Interface call on ToVirtual(NewObject) devirtualizes; opaque Virtual param stays dispatched. */
	static function testInterfaceConcreteVsOpaque():Void {
		var entryName = IrInterfaceDispatch.entryName("IGet", "get");
		// Opaque interface parameter: must remain $interface-call
		var b = new IrBuilder();
		var iv = b.argument("iv", Virtual("IGet"));
		b.returnValue(b.call(entryName, [iv], I32));
		var opaqueCaller = b.finish("callOpaque", I32, Ordinary);

		// Concrete ToVirtual(NewObject("Sub")): must devirtualize directly to Sub.get
		b = new IrBuilder();
		var subObj = b.newObject("Sub");
		b.fieldSet(subObj, "v", b.constInt(7));
		var virt = b.toVirtual(subObj, Virtual("IGet"));
		var r1 = b.call(entryName, [virt], I32); // Sub.get -> 27
		var r2 = b.methodCall(virt, "get", [], I32); // Sub.get -> 27
		b.returnValue(b.add(r1, r2));
		var mainFn = b.finish("main", I32, Ordinary);

		var program = makeProgram([opaqueCaller, mainFn]);
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var opaqueStats = countOps(findFn(program, "callOpaque"));
		expect(opaqueStats.directCalls == 1 && opaqueStats.callTargets[0] == entryName,
			"expected opaque Virtual call to keep dispatch entry");

		var mainStats = countOps(findFn(program, "main"));
		expect(mainStats.methodCalls == 0, "expected 0 MethodCalls in main");
		expect(mainStats.directCalls == 2 && mainStats.callTargets[0] == "Sub.get"
			&& mainStats.callTargets[1] == "Sub.get",
			'expected [Sub.get, Sub.get], got ${mainStats.callTargets}');
		expect(mainStats.receiverChecks == 0, "expected 0 $receiver:check for NewObject");
		expect(runEntry(program) == 54, "expected 27 + 27 == 54");
	}

	/** 7. Value-object MethodCall is left untouched (so value-lane ABI passes see MethodCall). */
	static function testValueObjectPreserved():Void {
		var b = new IrBuilder();
		var vp = b.argument("vp", Obj("ValPoint"));
		b.returnValue(b.methodCall(vp, "get", [], I32));
		var fn = b.finish("callVal", I32, Ordinary);

		var program = makeProgram([fn], "callVal");
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "callVal"));
		expect(stats.methodCalls == 1, "expected value-object MethodCall to be preserved");
		expect(stats.directCalls == 0, "expected 0 direct Calls for value object");
	}

	public static function main():Void {
		testMonomorphicWithNullCheck();
		testNonNullReceiversElideCheck();
		testDoubleCallSingleCheck();
		testHierarchyMonomorphicVsPolymorphic();
		testExactReceiverDevirtualizesPolymorphic();
		testInterfaceConcreteVsOpaque();
		testValueObjectPreserved();
		Sys.println("IrDevirtualizationMain OK");
	}
}
