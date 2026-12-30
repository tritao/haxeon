import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.IrInliner;
import compiler.ir.passes.cleanup.IrPostInlineCleanup;
import compiler.ir.passes.objects.IrDevirtualization;
import compiler.ir.passes.objects.IrInterfaceDispatch;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrFactReader;
import runtime.ValueText;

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
		var self = b.argument("this", Obj(SymbolTable.intern("Leaf")));
		b.returnValue(b.fieldGet(self, "v", I32));
		var leafGet = b.finish("Leaf.get", I32, Ordinary);

		// Leaf.inc(this: Obj(Leaf), d: I32): I32 -> this.v + d
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Leaf")));
		var d = b.argument("d", I32);
		b.returnValue(b.add(b.fieldGet(self, "v", I32), d));
		var leafInc = b.finish("Leaf.inc", I32, Ordinary);

		// Leaf.selfCall(this: Obj(Leaf)): I32 -> this.get()
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Leaf")));
		b.returnValue(b.methodCall(self, "get", [], I32));
		var leafSelf = b.finish("Leaf.selfCall", I32, Ordinary);

		// Base.shared(this: Obj(Base)): I32 -> this.v + 100
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Base")));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(100)));
		var baseShared = b.finish("Base.shared", I32, Ordinary);

		// Base.poly(this: Obj(Base)): I32 -> this.v + 1
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Base")));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(1)));
		var basePoly = b.finish("Base.poly", I32, Ordinary);

		// Base.get(this: Obj(Base)): I32 -> this.v + 10
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Base")));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(10)));
		var baseGet = b.finish("Base.get", I32, Ordinary);

		// Sub.poly(this: Obj(Sub)): I32 -> this.v + 2
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Sub")));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(2)));
		var subPoly = b.finish("Sub.poly", I32, Ordinary);

		// Sub.get(this: Obj(Sub)): I32 -> this.v + 20
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("Sub")));
		b.returnValue(b.add(b.fieldGet(self, "v", I32), b.constInt(20)));
		var subGet = b.finish("Sub.get", I32, Ordinary);

		// ValPoint.get(this: Obj(ValPoint)): I32 -> this.x
		b = new IrBuilder();
		self = b.argument("this", Obj(SymbolTable.intern("ValPoint")));
		b.returnValue(b.fieldGet(self, "x", I32));
		var valGet = b.finish("ValPoint.get", I32, Ordinary);

		// Stub interface dispatch entry for IGet.get (for testing dispatch-entry devirtualization)
		var entryName = IrInterfaceDispatch.entryName("IGet", "get");
		b = new IrBuilder();
		var recv = b.argument("receiver", Virtual(SymbolTable.intern("IGet")));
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
		var p = b.argument("p", Obj(SymbolTable.intern("Leaf")));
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
		b.returnValue(b.call("callLeaf", [b.constNull(Obj(SymbolTable.intern("Leaf")))], I32));
		var mainNull = b.finish("mainNull", I32, Ordinary);
		var nullProg = makeProgram([callee, mainNull], "mainNull");
		IrDevirtualization.runProgram(nullProg);
		IrVerifier.verify(nullProg);
		var threw = false;
		try {
			runEntry(nullProg);
		} catch (e:Dynamic) {
			threw = ValueText.of(e).contains("Null access");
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

	/** 3. A check-free call followed by two calls on the same nullable parameter: only 1 $receiver:check emitted (second elided by IrNonNullFacts). */
	static function testDoubleCallSingleCheck():Void {
		var b = new IrBuilder();
		var p = b.argument("p", Obj(SymbolTable.intern("Leaf")));
		var local = b.newObject("Leaf");
		b.fieldSet(local, "v", b.constInt(3));
		var first = b.methodCall(local, "get", [], I32);
		var a = b.methodCall(p, "get", [], I32);
		var c = b.methodCall(p, "inc", [b.constInt(1)], I32);
		b.returnValue(b.add(first, b.add(a, c)));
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
		expect(stats.directCalls == 3, "expected 3 direct Calls in doubleCall");
		expect(stats.receiverChecks == 1, "expected only 1 $receiver:check for 2 calls on same receiver");
		expect(runEntry(program) == 24, "expected 3 + 10 + 11 == 24");
	}

	/** 4. Non-overridden base method devirtualized; polymorphic overridden method preserved. */
	static function testHierarchyMonomorphicVsPolymorphic():Void {
		var b = new IrBuilder();
		var p = b.argument("p", Obj(SymbolTable.intern("Base")));
		var s = b.methodCall(p, "shared", [], I32);
		var d = b.methodCall(p, "poly", [], I32);
		b.returnValue(b.add(s, d));
		var caller = b.finish("callBase", I32, Ordinary);

		b = new IrBuilder();
		var baseObj = b.newObject("Base");
		b.fieldSet(baseObj, "v", b.constInt(5));
		var subObj = b.newObject("Sub");
		b.fieldSet(subObj, "v", b.constInt(5));
		var subAsBase = b.upcast(subObj, Obj(SymbolTable.intern("Base")));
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
		var subUp = b.upcast(subObj, Obj(SymbolTable.intern("Base")));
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
		var iv = b.argument("iv", Virtual(SymbolTable.intern("IGet")));
		b.returnValue(b.call(entryName, [iv], I32));
		var opaqueCaller = b.finish("callOpaque", I32, Ordinary);

		// Concrete ToVirtual(NewObject("Sub")): must devirtualize directly to Sub.get
		b = new IrBuilder();
		var subObj = b.newObject("Sub");
		b.fieldSet(subObj, "v", b.constInt(7));
		var virt = b.toVirtual(subObj, Virtual(SymbolTable.intern("IGet")));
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
		var vp = b.argument("vp", Obj(SymbolTable.intern("ValPoint")));
		b.returnValue(b.methodCall(vp, "get", [], I32));
		var fn = b.finish("callVal", I32, Ordinary);

		var program = makeProgram([fn], "callVal");
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var stats = countOps(findFn(program, "callVal"));
		expect(stats.methodCalls == 1, "expected value-object MethodCall to be preserved");
		expect(stats.directCalls == 0, "expected 0 direct Calls for value object");
	}

	/** A `Sub` with `v` set, as `view` (`Upcast` or `ToVirtual`) makes it. */
	static function subOf(b:IrBuilder, v:Int, type:IrType):IrValue {
		var made = b.newObject("Sub");
		b.fieldSet(made, "v", b.constInt(v));
		return switch type {
			case Virtual(_): b.toVirtual(made, type);
			default: b.upcast(made, type);
		};
	}

	/** `cond ? first : second`, merged in a phi of `type`; `first` and `second` are made in their branch. */
	static function diamond(b:IrBuilder, cond:IrValue, type:IrType, first:IrBuilder->IrValue,
			second:IrBuilder->IrValue):IrValue {
		var left = b.createBlock(), right = b.createBlock(), merge = b.createBlock();
		b.branch(cond, left, right);
		b.select(left);
		var a = first(b);
		b.jump(merge);
		b.select(right);
		var c = second(b);
		b.jump(merge);
		b.select(merge);
		return b.phi(type, [{block: left.id, value: a}, {block: right.id, value: c}]);
	}

	/**
	 * 8. A phi whose every input is a view of a new `Sub` (`IrExactValues`) is exactly a `Sub`, never null: its overridden
	 * method and its interface call go to `Sub` directly, with no receiver check, on a phi of the records. So does a loop's
	 * phi of such objects. A phi merging two classes, an argument or null keeps its dispatch.
	 */
	static function testExactPhiWebs():Void {
		var b = new IrBuilder(), cond = b.argument("cond", Bool);
		var merged = diamond(b, cond, Obj(SymbolTable.intern("Base")),
			b -> subOf(b, 10, Obj(SymbolTable.intern("Base"))), b -> subOf(b, 20, Obj(SymbolTable.intern("Base"))));
		b.returnValue(b.methodCall(merged, "poly", [], I32));
		var classWeb = b.finish("classWeb", I32, Ordinary);

		var entryName = IrInterfaceDispatch.entryName("IGet", "get");
		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		var views = diamond(b, cond, Virtual(SymbolTable.intern("IGet")),
			b -> subOf(b, 1, Virtual(SymbolTable.intern("IGet"))),
			b -> subOf(b, 2, Virtual(SymbolTable.intern("IGet"))));
		b.returnValue(b.add(b.call(entryName, [views], I32), b.methodCall(views, "get", [], I32)));
		var interfaceWeb = b.finish("interfaceWeb", I32, Ordinary);

		// var p:Base = new Sub(0); for (i in 0...n) p = new Sub(p.poly()); return p.poly();
		b = new IrBuilder();
		var n = b.argument("n", I32), entry = b.currentBlock();
		var header = b.createBlock(), body = b.createBlock(), exit = b.createBlock();
		var counts:Array<IrPhiInput> = [{block: entry.id, value: b.constInt(0)}],
			objects:Array<IrPhiInput> = [{block: entry.id, value: subOf(b, 0, Obj(SymbolTable.intern("Base")))}];
		b.jump(header);
		b.select(header);
		var counted = b.phi(I32, counts), current = b.phi(Obj(SymbolTable.intern("Base")), objects);
		b.branch(b.less(counted, n), body, exit);
		b.select(body);
		var made = b.newObject("Sub");
		b.fieldSet(made, "v", b.methodCall(current, "poly", [], I32));
		counts.push({block: body.id, value: b.add(counted, b.constInt(1))});
		objects.push({block: body.id, value: b.upcast(made, Obj(SymbolTable.intern("Base")))});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.methodCall(current, "poly", [], I32));
		var loopWeb = b.finish("loopWeb", I32, Ordinary);

		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		var twoClasses = diamond(b, cond, Obj(SymbolTable.intern("Base")),
			b -> subOf(b, 10, Obj(SymbolTable.intern("Base"))), b -> {
				var base = b.newObject("Base");
				b.fieldSet(base, "v", b.constInt(20));
				base;
			});
		b.returnValue(b.methodCall(twoClasses, "poly", [], I32));
		var classesWeb = b.finish("twoClassesWeb", I32, Ordinary);

		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		var given = b.argument("given", Obj(SymbolTable.intern("Base")));
		var withArgument = diamond(b, cond, Obj(SymbolTable.intern("Base")),
			b -> subOf(b, 10, Obj(SymbolTable.intern("Base"))), b -> given);
		b.returnValue(b.methodCall(withArgument, "poly", [], I32));
		var argumentWeb = b.finish("argumentWeb", I32, Ordinary);

		b = new IrBuilder();
		cond = b.argument("cond", Bool);
		var withNull = diamond(b, cond, Obj(SymbolTable.intern("Base")),
			b -> subOf(b, 10, Obj(SymbolTable.intern("Base"))), b -> b.constNull(Obj(SymbolTable.intern("Base"))));
		b.returnValue(b.methodCall(withNull, "poly", [], I32));
		var nullWeb = b.finish("nullWeb", I32, Ordinary);

		var program = makeProgram([classWeb, interfaceWeb, loopWeb, classesWeb, argumentWeb, nullWeb], "classWeb");
		IrDevirtualization.runProgram(program);
		IrVerifier.verify(program);

		var classStats = countOps(findFn(program, "classWeb"));
		expect(classStats.methodCalls == 0 && classStats.callTargets.join(",") == "Sub.poly",
			'expected the phi of new Subs to call Sub.poly, got ${classStats.callTargets}');
		expect(classStats.receiverChecks == 0, "expected no $receiver:check on a phi of new objects");
		var interfaceStats = countOps(findFn(program, "interfaceWeb"));
		expect(interfaceStats.methodCalls == 0 && interfaceStats.callTargets.join(",") == "Sub.get,Sub.get",
			'expected the phi of interface views of new Subs to call Sub.get, got ${interfaceStats.callTargets}');
		expect(interfaceStats.receiverChecks == 0, "expected no $receiver:check on a phi of interface views");
		var loopStats = countOps(findFn(program, "loopWeb"));
		expect(loopStats.methodCalls == 0 && loopStats.callTargets.join(",") == "Sub.poly,Sub.poly",
			'expected a loop phi of new Subs to call Sub.poly, got ${loopStats.callTargets}');
		expect(loopStats.receiverChecks == 0, "expected no $receiver:check on a loop phi of new objects");
		for (name in ["twoClassesWeb", "argumentWeb", "nullWeb"])
			expect(countOps(findFn(program, name)).methodCalls == 1, 'expected $name to keep its dispatch');

		var interp = new IrInterpreter(program);
		expect(interp.run("classWeb", [true]) == 12 && interp.run("classWeb", [false]) == 22,
			"classWeb result mismatch");
		expect(interp.run("interfaceWeb", [true]) == 42 && interp.run("interfaceWeb", [false]) == 44,
			"interfaceWeb result mismatch");
		// v: 0, then poly (v + 2) three times: 2, 4, 6; the last poly: 8.
		expect(interp.run("loopWeb", [3]) == 8 && interp.run("loopWeb", [0]) == 2, "loopWeb result mismatch");
		expect(interp.run("twoClassesWeb", [true]) == 12 && interp.run("twoClassesWeb", [false]) == 21,
			"twoClassesWeb result mismatch");
		expect(interp.run("nullWeb", [true]) == 12, "nullWeb result mismatch");
		var threw = false;
		try {
			interp.run("nullWeb", [false]);
		} catch (e:Dynamic) {
			threw = true;
		}
		expect(threw, "expected the kept dispatch of nullWeb to fail on its null input");
	}

	/**
	 * 9. Devirtualization, inlining and SRoA compound: a phi of new `Sub`s calls `Sub.get` on a phi of the records, the call is
	 * inlined into a field read of that phi, and the post-inline cleanup replaces the records by a phi of their field.
	 */
	static function testExactPhiWebInlinesAndScalarizes():Void {
		var b = new IrBuilder(), cond = b.argument("cond", Bool);
		var merged = diamond(b, cond, Obj(SymbolTable.intern("Base")),
			b -> subOf(b, 10, Obj(SymbolTable.intern("Base"))), b -> subOf(b, 30, Obj(SymbolTable.intern("Base"))));
		b.returnValue(b.methodCall(merged, "get", [], I32));
		var program = makeProgram([b.finish("main", I32, Ordinary)]);
		IrDevirtualization.runProgram(program);
		IrInliner.run(program, TargetProfile.hashLink);
		var cleanup = new IrPostInlineCleanup(IrObjectTable.of([for (object in program.objects) object.name => object]),
			new IrPassScratch(), null, false, false);
		program.functions = [
			for (fn in program.functions)
				fn.name == "main" ? cleanup.transform(fn, 0, new IrFactReader(cleanup, null, null)) : fn
		];
		IrVerifier.verify(program);
		var main = findFn(program, "main"), stats = countOps(main);
		expect(stats.methodCalls == 0 && stats.directCalls == 0, 'expected Sub.get inlined, got ${stats.callTargets}');
		expect(IrRows.count(main, IrOpcode.NewObject) == 0, "expected the inlined phi of records to be replaced");
		var interp = new IrInterpreter(program);
		expect(interp.run("main", [true]) == 30 && interp.run("main", [false]) == 50, "inlined web result mismatch");
	}

	public static function main():Void {
		testMonomorphicWithNullCheck();
		testNonNullReceiversElideCheck();
		testDoubleCallSingleCheck();
		testHierarchyMonomorphicVsPolymorphic();
		testExactReceiverDevirtualizesPolymorphic();
		testInterfaceConcreteVsOpaque();
		testValueObjectPreserved();
		testExactPhiWebs();
		testExactPhiWebInlinesAndScalarizes();
		println("IrDevirtualizationMain OK");
	}
}
