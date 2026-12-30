import compiler.CompileOptions;
import compiler.Frontend;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.passes.IrInliner;
import compiler.ir.passes.scalars.IrScalarArguments;

class InlinerMain {
	static function main():Void {
		callerBudget();
		wave3BudgetAndLoopReserve();
		var scalarCalls = Frontend.compile("struct Pair { public var x:Int; public var y:Int; "
			+ "public function new(x:Int, y:Int) { this.x = x; this.y = y; } } "
			+ "function read(value:Pair):Int return value.x + value.y; "
			+ "function loop(value:Pair):Int { var total = 0; for (i in 0...4) total += read(value); return total; } "
			+ "function main():Int return loop(new Pair(1, 2));");
		IrScalarArguments.rewrite(scalarCalls);
		IrInliner.run(scalarCalls, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(scalarCalls);
		expect(allocations(programFunction(scalarCalls, named("loop"))) == 0,
			"a direct scalar argument does not allocate a temporary when ordinary inlining is disabled");
		expect(allocations(programFunction(scalarCalls, "$scalar-arguments:" + named("read"))) == 0,
			"the specialized callee keeps its value argument in scalar slots");
		var nestedCalls = Frontend.compile("struct Inner { public var n:Int; public var label:String; "
			+ "public function new(n:Int, label:String) { this.n = n; this.label = label; } } "
			+ "struct Outer { public var inner:Inner; public var extra:Int; "
			+ "public function new(inner:Inner) { this.inner = inner; extra = 1; } } "
			+ "function read(value:Outer):Int { if (value.extra > 0) value.inner.n += 1; "
			+ "return value.inner.n + value.inner.label.byteLength(); } "
			+ "function main():Int return read(new Outer(new Inner(1, 'a')));");
		IrScalarArguments.rewrite(nestedCalls);
		IrInliner.run(nestedCalls, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(nestedCalls);
		expect(allocations(programFunction(nestedCalls, "$scalar-arguments:" + named("read"))) == 0,
			"a nested managed value argument stays scalar across a branch");
		var receiverProgram =
			Frontend.compile("struct Value { public final n:Int; public function new(n:Int) this.n = n; "
			+ "public function doubled():Int return n * 2; public function inspect():Int return observe(doubled()); } "
			+ "function observe(n:Int):Int return n; function make():Value return new Value(21); "
			+ "function read():Int return make().inspect(); function main():Int return read();");
		compiler.ir.passes.values.IrValueConstructors.rewrite(receiverProgram);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(receiverProgram);
		IrScalarArguments.rewrite(receiverProgram);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(receiverProgram);
		IrInliner.run(receiverProgram, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(receiverProgram);
		expect(allocations(programFunction(receiverProgram, named("read"))) == 0,
			"a fresh receiver stays scalar through a read-only method that calls out");
		expect(allocations(programFunction(receiverProgram, "$scalar-arguments:Value.inspect")) == 0,
			"a read-only receiver stays scalar through its own nested method");
		expect(new compiler.ir.inspect.IrInterpreter(receiverProgram).run(named("main")) == 42,
			"a scalar fresh receiver preserves its result");
		var nestedConstructors =
			Frontend.compile("struct Child { public final text:String; public function new(text:String) this.text = text; } "
			+ "struct Parent { public final child:Child; public function new(text:String) child = new Child(text); } "
			+ "function make():Parent return new Parent('managed'); function main():Int return make().child.text.byteLength();");
		compiler.ir.passes.values.IrValueConstructors.rewrite(nestedConstructors);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(nestedConstructors);
		IrScalarArguments.rewrite(nestedConstructors);
		IrInliner.run(nestedConstructors, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(nestedConstructors);
		expect(allocations(programFunction(nestedConstructors, "$scalar-arguments:" + named("make"))) == 0,
			"nested value constructors stay scalar when ordinary inlining is disabled");
		var equality =
			Frontend.compile("struct Value implements Equatable { public final x:Float; public function new(x:Float) this.x = x; } "
			+ "class Exact { public final v:Value; public function new(v:Value) this.v = v; } "
			+ "class Holder { final exact:Null<Exact>; public var value(get, never):Value; public function new() exact = null; "
			+ "inline function get_value():Value return exact == null ? new Value(4) : exact.v; } "
			+ "function same(a:Holder, b:Holder):Bool return std.Equality.equals(a.value, b.value); "
			+ "function main():Int return same(new Holder(), new Holder()) ? 42 : 0;");
		compiler.ir.passes.values.IrValueConstructors.rewrite(equality);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(equality);
		IrScalarArguments.rewrite(equality);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(equality);
		IrInliner.run(equality, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(equality);
		expect(allocations(programFunction(equality, named("same"))) == 0,
			"generated equality accepts scalar getter results without allocating with inlining disabled");
		expect(new compiler.ir.inspect.IrInterpreter(equality).run(named("main")) == 42,
			"scalar generated equality preserves its result");
		var capturedValue =
			Frontend.compile("struct Child { public final text:String; public function new(text:String) this.text = text; } "
			+ "struct Value { public final child:Child; public final number:Int; public function new(text:String, number:Int) { "
			+ "child = new Child(text); this.number = number; } } "
			+ "function make():Value return new Value('managed', 1); "
			+ "function capture(flag:Bool):Void->Int { var value = make(), extra = value.number; "
			+ "if (flag) return function() return value.number + (value.child.text == \"managed\" ? 7 : 0) + extra; "
			+ "return function() return value.number + (value.child.text == \"managed\" ? 7 : 0) + extra; } "
			+ "function escape():Dynamic { var value = make(); var f = function() return value.number; "
			+ "if (f() == 0) return null; return value; } "
			+ "function main():Int return capture(true)() + capture(false)();");
		compiler.ir.passes.values.IrValueConstructors.rewrite(capturedValue);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(capturedValue);
		IrScalarArguments.rewrite(capturedValue);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(capturedValue);
		IrInliner.run(capturedValue, compiler.ir.pipeline.TargetProfile.hashLink,
			new CompileOptions({inlining: false}));
		IrVerifier.verify(capturedValue);
		expect(allocations(programFunction(capturedValue, named("capture"))) == 2,
			"a value copied into either escaping closure remains scalar; only the closure environments allocate");
		expect(allocations(programFunction(capturedValue, named("escape"))) >= 2,
			"a value returned through Dynamic still allocates at its escape boundary");
		var nativeHandler =
			Frontend.compile("struct Full { public final x:Float; public function new(x:Float) this.x = x; } "
			+ "struct Narrow { public var n:Int16; public function new() n = 0; } "
			+ "class Handler { public function new() {} "
			+ "public function read(v:Full, callback:Void->Void):Float { try { callback(); return v.x; } catch (_:Dynamic) return v.x; } "
			+ "public function narrow(v:Narrow, callback:Void->Void):Int { try { callback(); return cast v.n; } catch (_:Dynamic) return 0; } } "
			+ "function noop():Void {} function main():Int { var h = new Handler(); "
			+ "return h.read(new Full(42), noop) == 42 && h.narrow(new Narrow(), noop) == 0 ? 42 : 0; }");
		compiler.ir.passes.values.IrValueConstructors.rewrite(nativeHandler);
		compiler.ir.passes.values.IrValuePhiScalarization.rewrite(nativeHandler);
		IrScalarArguments.rewrite(nativeHandler);
		IrVerifier.verify(nativeHandler);
		var nativeClone = false, narrowClone = false;
		for (fn in nativeHandler.functions) {
			if (fn.name == "$scalar-arguments:Handler.read")
				nativeClone = true;
			if (fn.name == "$scalar-arguments:Handler.narrow")
				narrowClone = true;
		}
		expect(nativeClone, "full-width native value arguments stay scalar across exception handlers");
		expect(!narrowClone, "narrow native fields keep their stored representation across exception handlers");
		var source =
			"@:value class P { public var a:Int; public function new(a:Int) this.a = a; public function twiceA():Int return a + a; } "
			+ "function twice(x:Int):Int return x + x; "
			+ "inline function pickFirst(flag:Bool, a:Int, b:Int):Int { if (flag) return a; return b; } "
			+ "function loops(n:Int):Int { var total = 0; for (i in 0...n) total += i; return total; } "
			+ "function fib(n:Int):Int return n < 2 ? n : fib(n - 1) + fib(n - 2); "
			+ "function withTry(n:Int):Int { try { return n; } catch (error:Dynamic) { return 0; } } "
			+ "function main():Int { var p = new P(4); return twice(3) + pickFirst(true, 1, 2) + p.twiceA() + loops(4) + fib(5) + withTry(1); }";
		var program = Frontend.compile(source);
		var before:Map<String, IrFunction> = [];
		for (fn in program.functions)
			before.set(fn.name, fn);
		var originals = program.functions.copy(), cache = new InlinerSession();
		var changed = cache.run(program).length;
		IrVerifier.verify(program);
		var after:Map<String, IrFunction> = [];
		for (fn in program.functions)
			after.set(fn.name, fn);
		expect(changed > 0, "the inliner should rewrite at least one function");
		expect(after.get(named("twice")) == before.get(named("twice")),
			"a function with no inlinable calls keeps its identity");
		var mainCalls = callsIn(Needed.present(after.get(named("main")), "after main"));
		expect(mainCalls.indexOf(named("twice")) < 0, "twice should be inlined into main");
		expect(mainCalls.indexOf(named("pickFirst")) < 0,
			"an inline function with several returns should be inlined into main");
		expect(mainCalls.indexOf("P.twiceA") < 0, "a value class method should be inlined into main");
		expect(mainCalls.indexOf(named("fib")) >= 0, "a recursive function must stay a call");
		expect(mainCalls.indexOf(named("withTry")) >= 0, "a callee with exception handling must stay a call");
		expect(callsIn(Needed.present(after.get(named("fib")), "after fib")).indexOf(named("fib")) >= 0,
			"recursion must not be unrolled away");
		expect(before.get(named("main")) != after.get(named("main")),
			"the original main must be left untouched for the IR cache");
		expect(callsIn(Needed.present(before.get(named("main")), "before main")).indexOf(named("twice")) >= 0,
			"the cached IR of main must still contain the call");
		// Scalar replacement removes an allocation that never leaves its block, and only then.
		var scalarProgram =
			Frontend.compile("@:value class P { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } "
			+ "public function sum():Int return a + b; } function keep(p:P):Int { var t = 0; for (i in 0...3) t += p.a * i; return t; } "
			+ "function gone():Int { var p = new P(1, 2); return p.sum(); } "
			+ "function escapes():Int { var p = new P(1, 2); return keep(p); } function main():Int return gone() + escapes();");
		IrInliner.run(scalarProgram, compiler.ir.pipeline.TargetProfile.wasm);
		IrVerifier.verify(scalarProgram);
		expect(allocations(programFunction(scalarProgram, named("gone"))) == 0,
			"an object used only through fields in one block should be scalar replaced");
		expect(allocations(programFunction(scalarProgram, named("escapes"))) == 1,
			"an object passed to a call that is not inlined must stay allocated");
		// Uses spread over branches and loops turn fields into phis. That only pays when the allocation runs repeatedly, so an
		// object created once keeps its allocation and one created inside a loop loses it.
		var flowProgram =
			Frontend.compile("@:value class Acc { public var count:Int = 0; public var total:Int = 0; public function new() {} "
			+ "public function add(v:Int):Void { count = count + 1; total = total + v; } } "
			+ "function keep(a:Acc):Int { var t = 0; for (i in 0...3) t += a.total * i; return t; } "
			+ "function branches(flag:Bool):Int { var a = new Acc(); a.add(1); if (flag) a.add(2); return a.total; } "
			+ "function loops(n:Int):Int { var a = new Acc(); for (i in 0...n) a.add(i); return a.total + a.count; } "
			+ "function perIteration(n:Int):Int { var t = 0; for (i in 0...n) { var a = new Acc(); a.add(i); if (i % 2 == 0) a.add(1); t += a.total; } return t; } "
			+ "function perIterationNested(n:Int):Int { var t = 0; for (i in 0...n) { var a = new Acc(); for (j in 0...3) a.add(j); t += a.total + a.count; } return t; } "
			+ "function late(n:Int):Int { var a = new Acc(); for (i in 0...n) a.add(i); return keep(a); } "
			+ "function guarded(n:Int):Int { var a = new Acc(); try { a.add(n); } catch (e:Dynamic) { return -1; } return a.total; } "
			+ "function main():Int return branches(true) + loops(3) + perIteration(4) + perIterationNested(2) + late(3) + guarded(2);");
		IrInliner.run(flowProgram, compiler.ir.pipeline.TargetProfile.wasm);
		IrVerifier.verify(flowProgram);
		for (name in ["branches", "loops"])
			expect(allocations(programFunction(flowProgram, named(name))) == 1,
				'$name allocates once, and needs phis to replace it');
		// An argument is a copy, but keep only reads it and stores nothing, so the copy is dropped.
		expect(allocations(programFunction(flowProgram, named("late"))) == 1,
			"late passes its object to keep without copying it");
		var returnedValue =
			Frontend.compile("@:value class Box { public var value:Int; public function new(value:Int) this.value = value; } "
			+ "function identity(box:Box):Box return box; function main():Int { var original = new Box(1); var copy = original; copy.value = 2; "
			+ "var returned = identity(copy); returned.value = 3; return original.value; }");
		IrInliner.run(returnedValue, compiler.ir.pipeline.TargetProfile.wasm);
		if (new compiler.ir.inspect.IrInterpreter(returnedValue).run(named("main")) != 1)
			throw "a value copy returned by a read-only callee must remain independent of its source";
		for (name in ["perIteration", "perIterationNested"])
			expect(allocations(programFunction(flowProgram, named(name))) == 0,
				'$name allocates every iteration, so it should be replaced even with phis');
		expect(allocations(programFunction(flowProgram, named("guarded"))) <= 1,
			"an object in a function with exception handling is handled safely");
		// Where a value field is stored inline, `field = new V(...)` writes into the slot instead of allocating.
		var slotSource =
			"@:value class S { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } } "
			+ "class H { public var s:S; public function new() { s = new S(0, 0); } public function set(a:Int):Void { s = new S(a, 1); } } "
			+ "function main():Int { var h = new H(); h.set(3); return h.s.a; }";
		var slotProgram = Frontend.compile(slotSource);
		IrInliner.run(slotProgram, compiler.ir.pipeline.TargetProfile.hashLink);
		IrVerifier.verify(slotProgram);
		expect(allocations(programFunction(slotProgram, "H.set")) == 0,
			"storing a new value into an inline field should not allocate");
		var nestedSlotSource = "@:value class Inner { public var a:Int = 0; public function new() {} } "
			+ "@:value class Outer { public var inner:Inner; public function new(a:Int) { inner = new Inner(); inner.a = a; } } "
			+ "class Holder { public var value:Outer; public function new() value = new Outer(0); public function set(a:Int):Void { value = new Outer(a); } } "
			+ "function main():Int { var h = new Holder(); h.set(3); return h.value.inner.a; }";
		var nestedSlotProgram = Frontend.compile(nestedSlotSource);
		IrInliner.run(nestedSlotProgram, compiler.ir.pipeline.TargetProfile.hashLink);
		IrVerifier.verify(nestedSlotProgram);
		expect(allocations(programFunction(nestedSlotProgram, "Holder.set")) == 0,
			"constructing a nested value into an inline field should not allocate");
		var boxedProgram = Frontend.compile(slotSource);
		IrInliner.run(boxedProgram, compiler.ir.pipeline.TargetProfile.wasm);
		expect(allocations(programFunction(boxedProgram, "H.set")) == 1,
			"a target without inline value fields keeps the allocation");
		// A copy stays whenever the callee could observe the difference.
		var readsOnlyBody = "function readsOnly(b:Box):Int { var t = 0; for (i in 0...3) t += b.v * i; return t; }";
		var elisionSource =
			(readsOnlyBody:String) -> ("@:value class Box { public var v:Int; public function new(v:Int) this.v = v; } "
			+ "class Sink { public static var kept:Box = new Box(0); } "
			+ readsOnlyBody
			+ " "
			+ "function writes(b:Box):Int { for (i in 0...3) b.v = b.v + i; return b.v; } "
			+ "function escapes(b:Box):Int { Sink.kept = b; return 1; } "
			+ "function storesElsewhere(b:Box, other:Box):Int { var t = 0; for (i in 0...3) { other.v = other.v + 1; t += b.v; } return t; } "
			+ "function noise():Int return 3; "
			+ "function pureCaller(x:Box):Int return readsOnly(x); "
			+ "function writeCaller(x:Box):Int return writes(x); "
			+ "function escapeCaller(x:Box):Int return escapes(x); "
			+ "function storeCaller(x:Box, y:Box):Int return storesElsewhere(x, y); "
			+ "function gapCaller(x:Box):Int { return readsOnlyWith(x, noise()); } "
			+ "function readsOnlyWith(b:Box, n:Int):Int { var t = 0; for (i in 0...n) t += b.v; return t; } "
			+ "function main():Int { var a = new Box(2); var b = new Box(3); return pureCaller(a) + writeCaller(a) + escapeCaller(a) + storeCaller(a, b) + gapCaller(a); }");
		var elisionProgram = Frontend.compile(elisionSource(readsOnlyBody));
		var elisionOriginals = elisionProgram.functions.copy(),
			elisionCache = new InlinerSession();
		elisionCache.run(elisionProgram);
		IrVerifier.verify(elisionProgram);
		expect(allocations(programFunction(elisionProgram, named("pureCaller"))) == 0,
			"a read-only, store-free callee gets the source itself");
		// Editing the callee so that it writes its parameter must give the caller its copy back.
		var writingBody =
			"function readsOnly(b:Box):Int { var t = 0; for (i in 0...3) { b.v = b.v + 1; t += b.v; } return t; }";
		var editedElision = Frontend.compile(elisionSource(writingBody));
		var elisionHybrid:Array<IrFunction> = [];
		for (fn in elisionOriginals)
			elisionHybrid.push(fn.name == named("readsOnly") ? programFunction(editedElision, named("readsOnly")) : fn);
		elisionProgram.functions = elisionHybrid;
		var elisionChanged = elisionCache.run(elisionProgram);
		expect(elisionChanged.indexOf(named("pureCaller")) >= 0,
			"a caller whose callee started writing its parameter is reported as changed");
		expect(allocations(programFunction(elisionProgram, named("pureCaller"))) == 1,
			"the caller gets its copy back once the callee writes the parameter");
		expect(allocations(programFunction(elisionProgram, named("writeCaller"))) == 1,
			"a callee that writes its parameter must get a copy");
		expect(allocations(programFunction(elisionProgram, named("escapeCaller"))) == 1,
			"a callee that stores its parameter must get a copy");
		// Both arguments are copies: one is written by the callee, and the other could alias what the callee stores into.
		expect(allocations(programFunction(elisionProgram, named("storeCaller"))) == 2,
			"a callee that stores elsewhere could alias the source, so it gets a copy");
		// A function's locations count from its declaration (`SourceLocation`), so an edit elsewhere in its file, or text moved
		// above it, leaves it unchanged; one whose own code changes is reported.
		var editBase =
			"function stay(x:Int):Int return x + 1;\nfunction edit(x:Int):Int return x + 2;\nfunction main():Int return stay(1) + edit(1);";
		var editCache = new InlinerSession();
		editCache.run(Frontend.compile(editBase));
		var tailEdit = editCache.run(Frontend.compile(editBase + "\nfunction extra():Int return 5;"));
		expect(tailEdit.indexOf(named("stay")) < 0 && tailEdit.indexOf(named("edit")) < 0,
			"an edit after a function leaves it unchanged");
		expect(tailEdit.indexOf(named("extra")) >= 0, "an added function is reported as changed");
		var bodyEdit = editCache.run(Frontend.compile(StringTools.replace(editBase, "x + 2", "x + 3")
			+ "\nfunction extra():Int return 5;"));
		expect(bodyEdit.indexOf(named("edit")) >= 0, "a function whose code changed is reported as changed");
		expect(bodyEdit.indexOf(named("stay")) < 0, "a function before the edit stays unchanged");
		var shiftedSource = "function pad():Int return 0;\n// a comment\n" + StringTools.replace(editBase, "x + 2",
			"x + 3")
			+ "\nfunction extra():Int return 5;";
		var shiftedProgram = Frontend.compile(shiftedSource), shifted = editCache.run(shiftedProgram);
		expect(shifted.indexOf(named("stay")) < 0 && shifted.indexOf(named("edit")) < 0,
			"a function moved down its file by lines inserted above it is unchanged");
		// It is the function a cold compile of the moved text makes.
		var coldProgram = Frontend.compile(shiftedSource);
		IrInliner.run(coldProgram, compiler.ir.pipeline.TargetProfile.wasm);
		expect(IrBodyCodec.encode(programFunction(shiftedProgram, named("stay")))
			.compare(IrBodyCodec.encode(programFunction(coldProgram, named("stay")))) == 0,
			"a function that only moved is the one a cold compile makes");
		var columnEdit =
			editCache.run(Frontend.compile(StringTools.replace(shiftedSource, "function stay", "function  stay")));
		expect(columnEdit.indexOf(named("stay")) >= 0, "a function whose own text changed is reported as changed");
		// A lambda's code fingerprint is its code's: different code has another.
		var printProgram =
			Frontend.compile("function first(x:Int):Int return x * 3 + 1; function second(x:Int):Int return x * 5 - 2; "
			+ "function main():Int return first(1) + second(2);"),
			first = programFunction(printProgram, named("first")),
			second = programFunction(printProgram, named("second")),
			firstPrint = IrBodyCodec.codeFingerprint(first);
		expect(compiler.abi.PositionalName.fingerprint(first, "", null) == firstPrint,
			"without a session the fingerprint is the function's own");
		expect(IrBodyCodec.codeFingerprint(second) != firstPrint, "different code has a different fingerprint");
		// A virtual call resolves when the receiver's class and all its subclasses share one implementation.
		var hierarchy =
			Frontend.compile("class Base { public var n:Int; public function new(n:Int) this.n = n; public function get():Int return n; "
			+ "public function twice():Int return n * 2; } class Derived extends Base { public function new(n:Int) super(n); "
			+ "override public function get():Int return n + 100; } class Leaf { public var v:Int; public function new(v:Int) this.v = v; "
			+ "public function value():Int return v; } class LeafChild extends Leaf { public function new(v:Int) super(v); } "
			+ "function viaBase(b:Base):Int return b.get() + b.twice(); function viaLeaf(l:Leaf):Int return l.value() + 1; "
			+ "function main():Int return viaBase(new Derived(1)) + viaLeaf(new LeafChild(2));");
		IrInliner.run(hierarchy, compiler.ir.pipeline.TargetProfile.wasm);
		IrVerifier.verify(hierarchy);
		var baseCalls = callsIn(programFunction(hierarchy, named("viaBase")));
		expect(baseCalls.indexOf("get") >= 0, "an overridden method must stay a virtual call");
		expect(baseCalls.indexOf("twice") < 0, "an inherited method nobody overrides resolves and inlines");
		expect(callsIn(programFunction(hierarchy, named("viaLeaf"))).indexOf("value") < 0,
			"a method with no override in the program resolves and inlines");
		// A memo entry records the objects its inlining looked at, so a class that none of them touched leaves it alone: it is kept
		// as it is, not worked out again to the same bytes.
		var grown =
			Frontend.compile("class Base { public var n:Int; public function new(n:Int) this.n = n; public function get():Int return n; "
			+ "public function twice():Int return n * 2; } class Derived extends Base { public function new(n:Int) super(n); "
			+ "override public function get():Int return n + 100; } class Leaf { public var v:Int; public function new(v:Int) this.v = v; "
			+ "public function value():Int return v; } class LeafChild extends Leaf { public function new(v:Int) super(v); } "
			+ "function viaBase(b:Base):Int return b.get() + b.twice(); function viaLeaf(l:Leaf):Int return l.value() + 1; "
			+ "function main():Int return viaBase(new Derived(1)) + viaLeaf(new LeafChild(2));");
		var grownPristine = grown.functions.copy(),
			grownObjects = grown.objects.copy(),
			grownCache = new InlinerSession();
		grownCache.run(grown);
		var memosBefore:Map<String, Int> = [for (fn in grown.functions) fn.name => grownCache.computedIn(fn.name)];
		grown.functions = grownPristine.copy();
		grown.objects = grownObjects.concat([
			{
				name: "Unrelated",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			}
		]);
		expect(grownCache.run(grown).length == 0,
			"a new class changes no function");
		for (name => memo in memosBefore)
			expect(grownCache.computedIn(name) == memo, 'a new class that $name never looked at must not redo it');
		// A stored scalar's width affects forwarding even when the type it is held in is unchanged.
		var narrowProgram = Frontend.compile('struct NarrowValue { public var text:String; public var value:UInt8; '
			+ 'public function new() { text = "x"; value = 0; } } '
			+ 'function writeAndRead(v:NarrowValue, n:Int):Int { v.value = cast n; return cast v.value; } '
			+ 'function main():Int return writeAndRead(new NarrowValue(), 257);'),
			narrowFunctions = narrowProgram.functions.copy(),
			narrowObjects = narrowProgram.objects.copy(),
			narrowCache = new InlinerSession();
		narrowCache.run(narrowProgram);
		var narrowMemo = narrowCache.computedIn(named("writeAndRead"));
		expect(narrowMemo != 0, "the narrow-field function should be memoized");
		narrowProgram.functions = narrowFunctions.copy();
		narrowProgram.objects = [for (object in narrowObjects)
			if (object.name != "NarrowValue") object else {
				name: object.name,
				isValue: object.isValue,
				nativeLayout: object.nativeLayout,
				base: object.base,
				interfaces: object.interfaces,
				methods: object.methods,
				fields: [for (field in object.fields)
					if (field.name != "value") field else {
						name: field.name,
						type: I8,
						nativeLayout: field.nativeLayout
					}]
			}];
		narrowCache.run(narrowProgram);
		expect(narrowCache.computedIn(named("writeAndRead")) != narrowMemo,
			"a width or signedness change must invalidate forwarding");

		// A new subclass that overrides a method resolved through its base changes the functions that looked at that base, and only those.
		grown.functions = grownPristine.copy();
		grown.objects = grownObjects.concat([
			{
				name: "Override",
				isValue: false,
				base: "Base",
				interfaces: [],
				fields: [],
				methods: [{name: "twice", functionName: compiler.ir.IrSymbol.of("Override.twice")}]
			}
		]);
		var overridden = grownCache.run(grown);
		expect(overridden.indexOf(named("viaBase")) >= 0,
			"a function that resolved a method through the base is redone when a subclass overrides it");
		expect(callsIn(programFunction(grown, named("viaBase"))).indexOf("twice") >= 0,
			"an overridden method is no longer inlined");
		expect(grownCache.computedIn(named("viaLeaf")) == memosBefore.get(named("viaLeaf")),
			"a function that never looked at the base is not redone");
		expect(overridden.indexOf(named("viaLeaf")) < 0, "a function that never looked at the base is not reported");
		// Unchanged input: every function keeps its inlined identity and nothing is reported as changed.
		var inlinedMain = after.get(named("main")),
			cleanedMain = cache.cleaned(named("main"));
		program.functions = originals.copy();
		expect(cache.run(program).length == 0,
			"an unchanged program must report no changed functions");
		expect(programFunction(program, named("main")) == inlinedMain,
			"an unchanged caller keeps its inlined identity");
		expect(cleanedMain != null && cache.cleaned(named("main")) == cleanedMain, "unchanged cleanup is reused");
		// Editing a callee changes exactly the functions that inlined it.
		var edited = Frontend.compile(StringTools.replace(source, "function twice(x:Int):Int return x + x;",
			"function twice(x:Int):Int return x * 2;"));
		var hybrid:Array<IrFunction> = [];
		for (fn in originals)
			hybrid.push(fn.name == named("twice") ? programFunction(edited, named("twice")) : fn);
		program.functions = hybrid;
		var names = cache.run(program);
		expect(names.indexOf(named("twice")) >= 0, "the edited callee is reported as changed");
		expect(names.indexOf(named("main")) >= 0, "a caller that inlined the edited callee is reported as changed");
		expect(names.indexOf(named("fib")) < 0 && names.indexOf(named("loops")) < 0,
			"functions that did not inline the callee are not reported");
		// The published encodings are reused: the edited callee reaches the inlined caller, and a repeat reports nothing.
		var editedMain = programFunction(program, named("main"));
		var prevInlinedMain = Needed.present(inlinedMain, "inlinedMain");
		expect(editedMain != prevInlinedMain
			&& !(IrBodyCodec.encode(editedMain).compare(IrBodyCodec.encode(prevInlinedMain)) == 0),
			"the inlined caller carries the edited callee");
		program.functions = hybrid;
		expect(cache.run(program).length == 0,
			"a repeated compile of the edit reports no changed functions");
		expect(programFunction(program, named("main")) == editedMain,
			"the caller keeps the identity of the edited inlined form");
		// A build that is not taken leaves what the taken one published: its run is undone with its transaction.
		program.functions = originals.copy();
		expect(cache.runDiscarded(program).indexOf(named("main")) >= 0,
			"a discarded build of the old callee changes the caller");
		program.functions = hybrid;
		expect(cache.run(program).length == 0, "what a taken build published is unaffected by a discarded build");
		expect(programFunction(program, named("main")) == editedMain,
			"the caller keeps the identity the taken build published");
		closureArgumentSplicing();
		Sys.println("PASS: inliner replaces small calls, keeps recursion and handlers, verifies, and leaves cached IR alone");
	}

	/**
	 * A small non-`inline` higher-order function that invokes a non-escaping closure parameter is spliced into callers
	 * passing a known closure, devirtualizing the `CallClosure` and eliminating its closure/environment allocation, while
	 * callers passing an unknown closure or helpers that escape the closure stay un-spliced.
	 */
	static function closureArgumentSplicing():Void {
		var makeSource = (bodyExpr:String) -> 'class Sink { public static var saved:Null<Int->Int> = null; } '
			+ 'function sumRange(n:Int, fn:Int->Int):Int { var total = 0; for (i in 0...n) total += fn(i); return total; } '
			+ 'function escapeRange(n:Int, @:escaping fn:Int->Int):Int { Sink.saved = fn; var total = 0; for (i in 0...n) total += fn(i); return total; } '
			+ 'function knownCaller(n:Int, scale:Int):Int return sumRange(n, x -> $bodyExpr); '
			+ 'function unknownCaller(n:Int, fn:Int->Int):Int return sumRange(n, fn); '
			+ 'function escapeCaller(n:Int, scale:Int):Int return escapeRange(n, x -> x + scale); '
			+ 'function main():Int return knownCaller(5, 3) + unknownCaller(5, x -> x + 1) + escapeCaller(5, 2);';
		var program = Frontend.compile(makeSource("x * scale + 1"));
		IrInliner.run(program, compiler.ir.pipeline.TargetProfile.hashLink);
		IrVerifier.verify(program);
		var known = programFunction(program, named("knownCaller"));
		expect(callsIn(known).indexOf(named("sumRange")) < 0,
			"known-closure call to non-escaping higher-order helper should be spliced");
		expect(IrRows.count(known, IrOpcode.CallClosure) == 0,
			"spliced higher-order helper should devirtualize CallClosure");
		expect(IrRows.count(known, IrOpcode.InstanceClosure) == 0 && allocations(known) == 0,
			"devirtualized capturing closure should eliminate InstanceClosure and environment allocation");
		var unknown = programFunction(program, named("unknownCaller"));
		expect(callsIn(unknown).indexOf(named("sumRange")) >= 0,
			"higher-order call with unknown closure parameter must not splice");
		var escaped = programFunction(program, named("escapeCaller"));
		expect(callsIn(escaped).indexOf(named("escapeRange")) >= 0,
			"higher-order helper that escapes its closure parameter must not splice");
		expect(new compiler.ir.inspect.IrInterpreter(program).run(named("knownCaller"), [5, 3]) == 35,
			"inlined higher-order closure must compute the exact result");
		// Incremental reuse: editing the lambda body updates the caller in the session.
		var session = new InlinerSession();
		var first = Frontend.compile(makeSource("x * scale + 1"));
		session.run(first);
		var edited = Frontend.compile(makeSource("x * scale + 2"));
		var changed = session.run(edited);
		IrVerifier.verify(edited);
		expect(changed.indexOf(named("knownCaller")) >= 0,
			"editing a spliced closure body reports its caller as changed");
		expect(new compiler.ir.inspect.IrInterpreter(edited).run(named("knownCaller"), [5, 3]) == 40,
			"warm-rebuilt spliced closure must compute the updated result");
	}

	/**
	 * The caller's budget: a callee no larger than its call is inlined into a caller of any size, any other shares a room that follows
	 * the caller's size, and one declared `inline` has only the absolute limits. A session's next build decides the same.
	 */
	static function callerBudget():Void {
		var cold = budgetProgram();
		IrInliner.run(cold, compiler.ir.pipeline.TargetProfile.hashLink);
		IrVerifier.verify(cold);
		checkBudget(cold, "cold");
		var session = new InlinerSession(), first = budgetProgram(), warm = budgetProgram(1);
		session.run(first);
		checkBudget(first, "session");
		var changed = session.run(warm);
		checkBudget(warm, "warm");
		expect(changed.indexOf("huge") >= 0 && changed.indexOf("small") < 0, "an edit of one caller redoes no other");
	}

	/** A function of `rows` instructions. */
	static function sum(name:String, rows:Int, hint = false):IrFunction {
		var b = new IrBuilder(), value = b.argument("value", I32), total = value;
		for (_ in 0...rows)
			total = b.add(total, value);
		b.returnValue(total);
		return b.finish(name, I32, Ordinary, null, hint);
	}

	/** A function of `own` instructions of its own that calls `callees` in turn. */
	static function caller(name:String, own:Int, callees:Array<String>):IrFunction {
		var b = new IrBuilder(), value = b.argument("value", I32), total = value;
		for (_ in 0...own)
			total = b.add(total, value);
		for (callee in callees)
			total = b.call(callee, callee == "forward" ? [total, value] : [total], I32);
		b.returnValue(total);
		return b.finish(name, I32, Ordinary);
	}

	/** The program of `callerBudget`, whose huge function has `edit` instructions more. */
	static function budgetProgram(edit = 0):IrProgram {
		var many = [for (_ in 0...20) "medium"],
			fnType = IrType.Function([I32], I32),
			made = new IrProgram("entry");
		made.functions.push(sum("tiny", 1));
		made.functions.push(sum("medium", 20));
		var forward = new IrBuilder(), first = forward.argument("a", I32), second = forward.argument("b", I32);
		forward.returnValue(forward.call("medium", [forward.add(first, second)], I32));
		made.functions.push(forward.finish("forward", I32, Ordinary));
		made.functions.push(sum("hinted", 40, true));
		var apply = new IrBuilder(),
			applyVal = apply.argument("value", I32),
			applyFn = apply.argument("fn", fnType),
			applyTotal = applyVal;
		for (_ in 0...15)
			applyTotal = apply.add(applyTotal, applyVal);
		apply.returnValue(apply.callClosure(applyFn, [applyTotal], I32));
		made.functions.push(apply.finish("applyClosure", I32, Ordinary));
		made.functions.push(caller("huge", 3100 + edit, [for (_ in 0...60) "tiny"].concat([
			"medium",
			"hinted",
			"forward"
		])));
		made.functions.push(caller("small", 4, many));
		made.functions.push(caller("larger", 400, many));
		made.functions.push(caller("hints", 4, [for (_ in 0...5) "hinted"]));
		var withClosure = new IrBuilder(), cwVal = withClosure.argument("value", I32), cwTotal = cwVal;
		for (_ in 0...5)
			cwTotal = withClosure.call("medium", [cwTotal], I32);
		var freshFn = withClosure.staticClosure("tiny", fnType);
		cwTotal = withClosure.call("applyClosure", [cwTotal, freshFn], I32);
		withClosure.returnValue(cwTotal);
		made.functions.push(withClosure.finish("closureArg", I32, Ordinary));
		var closureFirst = new IrBuilder(), cfVal = closureFirst.argument("value", I32), cfTotal = cfVal;
		for (_ in 0...6) {
			var cfFn = closureFirst.staticClosure("tiny", fnType);
			cfTotal = closureFirst.call("applyClosure", [cfTotal, cfFn], I32);
		}
		cfTotal = closureFirst.call("medium", [cfTotal], I32);
		closureFirst.returnValue(cfTotal);
		made.functions.push(closureFirst.finish("closureFirst", I32, Ordinary));
		made.functions.push(caller("entry", 0, ["huge", "small", "larger", "hints", "closureArg", "closureFirst"]));
		return made;
	}

	/** Checks which calls the inliner left in `callerBudget`'s program. */
	static function checkBudget(built:IrProgram, how:String):Void {
		var left = (name:String,
			callee:String) -> callsIn(programFunction(built, name)).filter(call -> call == callee).length;
		expect(left("huge", "tiny") == 0, 'a caller of any size takes every callee no larger than its call ($how)');
		expect(left("huge", "medium") == 1 && left("huge", "hinted") == 1,
			'a caller over the limit takes nothing that grows it ($how)');
		expect(left("huge", "forward") == 1, 'a callee that calls is not smaller than its call ($how)');
		expect(left("small", "medium") == 16,
			'a small caller has the least room ($how): ${left("small", "medium")}');
		expect(left("larger", "medium") == 10,
			'a larger caller has room for half its size ($how): ${left("larger", "medium")}');
		expect(left("hints", "hinted") == 0, 'a callee declared inline is not held to the room ($how)');
		expect(left("closureArg", "applyClosure") == 0 && left("closureArg", "tiny") == 0,
			'a callee given a fresh local closure is admitted past the room so its closure devirtualizes ($how)');
		expect(left("closureFirst", "applyClosure") == 0 && left("closureFirst", "medium") == 0,
			'fresh local closure inlines do not starve ordinary callees ($how)');
	}

	/**
	 * Wave-3 `IrInlineBudget` checks:
	 * 1. A 1-call constant-argument tail wrapper (e.g. `HashMap.set` -> `setEntry(..., true)`) counts as
	 *    `replacesCall` even in a huge caller (`> MaxInstructions`), while a wrapper with >2 constants or
	 *    extra arithmetic (`forward`) does not.
	 * 2. A tiny single-block `inline`-hinted leaf accessor (<= 3 non-const ops, <= 3 scalar constants, zero
	 *    calls/allocs/casts) is still admitted past `MaxInlines` (48) while charging `growth` and respecting
	 *    `MaxInstructions`, so it neither starves hot accessors nor unlocks unrelated non-hint callees.
	 * 3. Small single-block callees inside a natural loop have a dedicated `loopGrowth` reserve so earlier
	 *    cold/hinted preamble inlines do not starve hot loops (including after `expand()` splits a loop block).
	 */
	static function wave3BudgetAndLoopReserve():Void {
		var build = () -> {
			var made = new IrProgram("entry");
			// Targets of 1-call tail wrappers (too big to inline themselves).
			made.functions.push(sum("target", 40));
			var t2 = new IrBuilder(), t2a = t2.argument("a", I32);
			t2.argument("flag", Bool);
			var t2sum = t2a;
			for (_ in 0...40)
				t2sum = t2.add(t2sum, t2a);
			t2.returnValue(t2sum);
			made.functions.push(t2.finish("target2", I32, Ordinary));

			var t4 = new IrBuilder(), t4a = t4.argument("a", I32);
			t4.argument("c1", I32);
			t4.argument("c2", I32);
			t4.argument("c3", I32);
			var t4sum = t4a;
			for (_ in 0...40)
				t4sum = t4.add(t4sum, t4a);
			t4.returnValue(t4sum);
			made.functions.push(t4.finish("target4", I32, Ordinary));

			// 1-call constant-arg void wrapper (like HashMap.set): ConstBool #1; Call target2; ConstVoid; Return.
			var setWrap = new IrBuilder(), swA = setWrap.argument("a", I32);
			setWrap.call("target2", [swA, setWrap.constBool(true)], I32);
			setWrap.returnValue(setWrap.constVoid());
			made.functions.push(setWrap.finish("constWrap", Void, Ordinary));

			// Negative: 1-call wrapper with 3 scalar constants (> 2 cap) — must NOT count as replacesCall.
			var wideWrap = new IrBuilder(), wwA = wideWrap.argument("a", I32);
			wideWrap.returnValue(wideWrap.call("target4",
				[wwA, wideWrap.constInt(1), wideWrap.constInt(2), wideWrap.constInt(3)], I32));
			made.functions.push(wideWrap.finish("wideWrap", I32, Ordinary));

			// Negative: 2-call wrapper — must NOT count as replacesCall.
			var twoCalls = new IrBuilder(), tcA = twoCalls.argument("a", I32);
			var tc1 = twoCalls.call("target", [tcA], I32);
			twoCalls.returnValue(twoCalls.call("target", [tc1], I32));
			made.functions.push(twoCalls.finish("twoCalls", I32, Ordinary));

			// Tiny inline-hinted leaf (ConstInt; Mul; Add -> 2 non-const + 1 const): admitted past MaxInlines.
			var tinyLeaf = new IrBuilder(), tlA = tinyLeaf.argument("a", I32);
			var tlMul = tinyLeaf.mul(tlA, tinyLeaf.constInt(6));
			tinyLeaf.returnValue(tinyLeaf.add(tlMul, tlA));
			made.functions.push(tinyLeaf.finish("tinyLeaf", I32, Ordinary, null, true));

			// Larger inline-hinted leaf (12 adds): must NOT bypass MaxInlines.
			made.functions.push(sum("bigHint", 12, true));

			// Medium non-hint callee (15 adds): fits SmallBudget (24) and loop reserve, not replacesCall.
			made.functions.push(sum("loopMed", 15));

			// Multi-block inline-hinted callee for testing `budget.onExpand()` inside a loop.
			var branchHint = new IrBuilder(), bhA = branchHint.argument("a", I32);
			var bhThen = branchHint.createBlock(), bhElse = branchHint.createBlock();
			branchHint.branch(branchHint.less(bhA, branchHint.constInt(10)), bhThen, bhElse);
			branchHint.select(bhThen);
			branchHint.returnValue(branchHint.add(bhA, branchHint.constInt(1)));
			branchHint.select(bhElse);
			branchHint.returnValue(branchHint.sub(bhA, branchHint.constInt(1)));
			made.functions.push(branchHint.finish("branchHint", I32, Ordinary, null, true));

			// 1. Huge caller (> 3000 insns): admits constWrap, rejects wideWrap, twoCalls, tinyLeaf.
			var huge = new IrBuilder(), hVal = huge.argument("v", I32), hCur = hVal;
			for (_ in 0...3050)
				hCur = huge.add(hCur, hVal);
			huge.call("constWrap", [hCur], Void);
			hCur = huge.call("wideWrap", [hCur], I32);
			hCur = huge.call("twoCalls", [hCur], I32);
			hCur = huge.call("tinyLeaf", [hCur], I32);
			huge.returnValue(hCur);
			made.functions.push(huge.finish("hugeCaller", I32, Ordinary));

			// 2. Caller exhausting MaxInlines (48) with 50 inline-hinted calls, then calling tinyLeaf + bigHint + loopMed.
			made.functions.push(sum("pad", 4, true));
			var many = new IrBuilder(), mVal = many.argument("v", I32), mCur = mVal;
			for (_ in 0...50)
				mCur = many.call("pad", [mCur], I32);
			mCur = many.call("tinyLeaf", [mCur], I32);
			mCur = many.call("bigHint", [mCur], I32);
			mCur = many.call("loopMed", [mCur], I32);
			many.returnValue(mCur);
			made.functions.push(many.finish("pastMaxInlines", I32, Ordinary));

			// 3. Loop caller whose cold preamble burns `room` via `bigHint` calls, then runs a loop calling
			//    `branchHint` (triggers `expand()` inside loop) and `loopMed`, plus a cold `loopMed` after loop.
			var lc = new IrBuilder(), lcN = lc.argument("n", I32);
			var pre = lc.currentBlock(), header = lc.createBlock(), body = lc.createBlock(), exit = lc.createBlock();
			var acc0 = lcN;
			// 10 * 12 = 120 > MinGrowth (96), exhausting `room` before entering the loop.
			for (_ in 0...10)
				acc0 = lc.call("bigHint", [acc0], I32);
			var zero = lc.constInt(0), one = lc.constInt(1);
			lc.jump(header);
			lc.select(header);
			var iIn:Array<IrPhiInput> = [{block: pre.id, value: zero}];
			var aIn:Array<IrPhiInput> = [{block: pre.id, value: acc0}];
			var i = lc.phi(I32, iIn), a = lc.phi(I32, aIn);
			lc.branch(lc.less(i, lcN), body, exit);
			lc.select(body);
			var a1 = lc.call("branchHint", [a], I32);
			var a2 = lc.call("loopMed", [a1], I32);
			var nextI = lc.add(i, one);
			iIn.push({block: body.id, value: nextI});
			aIn.push({block: body.id, value: a2});
			lc.jump(header);
			lc.select(exit);
			// Cold call outside the loop: must remain un-inlined because `room` was already exhausted.
			var outVal = lc.call("loopMed", [a], I32);
			lc.returnValue(outVal);
			made.functions.push(lc.finish("loopCaller", I32, Ordinary));

			made.functions.push(caller("entry", 0, ["hugeCaller", "pastMaxInlines", "loopCaller"]));
			return made;
		};

		var verify = (built:IrProgram, how:String) -> {
			var left = (name:String,
				callee:String) -> callsIn(programFunction(built, name)).filter(call -> call == callee).length;
			expect(left("hugeCaller", "constWrap") == 0,
				'1-call constant-arg tail wrapper replaces call even in huge caller ($how)');
			expect(left("hugeCaller", "wideWrap") == 1 && left("hugeCaller", "twoCalls") == 1,
				'wrappers with >2 constants or >1 call do not bypass MaxInstructions ($how)');
			expect(left("hugeCaller", "tinyLeaf") == 1,
				'tinyLeaf still respects MaxInstructions in huge caller ($how)');
			expect(left("pastMaxInlines", "tinyLeaf") == 0,
				'tiny inline-hinted leaf is admitted past MaxInlines ($how)');
			expect(left("pastMaxInlines", "bigHint") == 1 && left("pastMaxInlines", "loopMed") == 1,
				'non-tiny hint and non-hint calls stay blocked past MaxInlines ($how)');
			expect(left("loopCaller", "branchHint") == 0, 'hinted call in loop is expanded ($how)');
			expect(left("loopCaller", "loopMed") == 1,
				'in-loop loopMed is admitted by loop reserve after expand(), while cold exit loopMed stays ($how): ${left("loopCaller", "loopMed")}');
		};

		var cold = build();
		IrInliner.run(cold, compiler.ir.pipeline.TargetProfile.hashLink);
		IrVerifier.verify(cold);
		verify(cold, "cold");

		var session = new InlinerSession(), warm = build();
		session.run(warm);
		IrVerifier.verify(warm);
		verify(warm, "session");
	}

	/** A function the test's source declares at its top, by the name it has in the program (`Frontend.functionName`). */
	static function named(name:String):String
		return Frontend.functionName(name);

	static function programFunction(program:IrProgram, name:String):IrFunction {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		throw 'Missing function $name';
	}

	static function allocations(fn:IrFunction):Int
		return IrRows.count(fn, IrOpcode.NewObject) + IrRows.count(fn, IrOpcode.ValueInit);

	static function callsIn(fn:IrFunction):Array<String> {
		var body = fn.body;
		return [
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call || body.opcode(row) == IrOpcode.MethodCall) body.symbol(row).name
		];
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
