import compiler.CompileOptions;
import compiler.Frontend;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.passes.inlining.IrInliner;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

/**
 * The parameters a function keeps local (`IrArgEscapeSummary.noEscapeArgMask`), and the inliner's splice of a callee over its
 * budget into a call that passes it a fresh allocation it keeps local (`IrInliner.allocationMaskOf`), which escape SRoA then
 * takes apart; a call whose allocation escapes anyway splices nothing.
 */
class ArgEscapeInliningMain {
	static final declarations = "class Point { public var x:Int; public var y:Int; "
		+ "public function new(x:Int, y:Int) { this.x = x; this.y = y; } } "
		+ "class Holder { public var point:Null<Point>; public function new() point = null; } "
		+ "class Store { public static var kept:Null<Point> = null; } "
		+ "class Failure extends Exception { public final code:Int; public function new(code:Int) { super('failure'); this.code = code; } } "
		+ "enum Shape { Circle(radius:Int); Rect(width:Int, height:Int); } ";

	static function main():Void {
		classifiesParameters();
		seesThroughInlinedHelpers();
		for (profile in [TargetProfile.hashLink, TargetProfile.portable, TargetProfile.wasm]) {
			splicesForFreshAllocations(profile);
			splicesForFreshResults(profile);
		}
		keepsEscapingCalls();
		holdsInASession();
		followsResultEscapeInASession();
		Sys.println("PASS: noEscapeArgMask classifies parameters; calls passing fresh local allocations splice medium helpers, "
			+ "which escape SRoA takes apart");
	}

	static function classifiesParameters():Void {
		var program = Frontend.compile(declarations
			+ "function reads(p:Point, q:Point):Int return p.x + q.y; "
			+ "function writes(p:Point, v:Int):Int { p.x = v; return p.y; } "
			+ "function returns(p:Point):Point return p; "
			+ "function throws(f:Failure):Int { if (f.code > 0) throw f; return f.code; } "
			+ "function storesField(h:Holder, p:Point):Int { h.point = p; return 0; } "
			+ "function storesStatic(p:Point):Int { Store.kept = p; return p.x; } "
			+ "function captures(p:Point):Void->Int return () -> p.x; "
			+ "function opaque(p:Point):Int return p.x; "
			+ "function passes(p:Point):Int return opaque(p) + 1; "
			+ "function comparesNull(p:Null<Point>):Bool return p == null; "
			+ "function toDynamic(p:Point):Dynamic return p; "
			+ "function payload(s:Shape):Int return switch s { case Rect(w, h): w * h; default: 0; }; "
			+ "function firstTwo(a:Array<Int>):Int return a[0] + a[1]; "
			+ "function anyIndex(a:Array<Int>, i:Int):Int return a[i]; "
			+ "function main():Int return 0;");
		expectMask(program, "reads", 3, "two parameters only read");
		expectMask(program, "writes", 1, "a parameter written through; an Int parameter has no bit");
		expectMask(program, "returns", 0, "a returned parameter");
		expectMask(program, "throws", 0, "a thrown parameter");
		expectMask(program, "storesField", 1, "a parameter stored into another object escapes, the receiver does not");
		expectMask(program, "storesStatic", 0, "a parameter stored into a static");
		expectMask(program, "captures", 0, "a parameter a closure captures");
		expectMask(program, "passes", 0, "a parameter passed to a call");
		expectMask(program, "comparesNull", 1, "a parameter compared with null");
		expectMask(program, "toDynamic", 0, "a parameter converted to Dynamic");
		expectMask(program, "payload", 1, "an enum parameter whose tag and payload are read");
		expectMask(program, "firstTwo", 1, "an array read at constant indices");
		expectMask(program, "anyIndex", 0, "an array read at a variable index");
	}

	/** A helper inlined into the function is seen through; one kept as a call is an escape. */
	static function seesThroughInlinedHelpers():Void {
		var program = Frontend.compile(declarations
			+ "function readX(p:Point):Int return p.x; "
			+ "function keep(p:Point):Int { Store.kept = p; return p.y; } "
			+ "function viaReader(p:Point):Int return readX(p) + 1; "
			+ "function viaKeeper(p:Point):Int return keep(p) + 1; "
			+ "function main():Int { var p = new Point(1, 2); return viaReader(p) + viaKeeper(p); }");
		expectMask(program, "viaReader", 0, "before inlining, a parameter passed to a helper");
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		IrVerifier.verify(program);
		expectMask(program, "viaReader", 1, "after inlining, a parameter the inlined helper only reads");
		expectMask(program, "viaKeeper", 0, "after inlining, a parameter the inlined helper stores into a static");
	}

	/** Medium helpers over the inliner's budget, each called with a fresh object, enum or array they keep local. */
	static final mediumHelpers =
		"function score(p:Point, k:Int):Int { var s = p.x * k + p.y * (k + 1) + p.x * (k + 2); "
		+ "s = (s ^ (p.x << 3)) + (s ^ (p.y << 5)) + (s ^ (p.x << 7)); "
		+ "s = s * 31 + p.y * 17 - p.x * 13 + (p.y ^ k); return s + p.x * p.y - (p.y >> 2); } "
		+ "function weigh(s:Shape, k:Int):Int return switch s { "
		+ "case Rect(w, h): var t = w * k + h * (k + 1); t = (t ^ (w << 3)) + (t ^ (h << 5)) + w * h * 7 - (h >> 1); t; "
		+ "default: k; }; "
		+ "function spread(a:Array<Int>, k:Int):Int { var t = a[0] * k + a[1] * (k + 1) + a[2] * (k + 2); "
		+ "t = (t ^ (a[0] << 3)) + (t ^ (a[1] << 5)) + (t ^ (a[2] << 7)); return t * 31 + a[0] * a[1] - a[2]; } ";

	static function splicesForFreshAllocations(profile:TargetProfile):Void {
		var source = declarations + mediumHelpers
			+ "function freshPoint(k:Int):Int return score(new Point(k, k + 1), k); "
			+ "function freshShape(k:Int):Int return weigh(Rect(k, k + 2), k); "
			+ "function freshArray(k:Int):Int return spread([k, k + 1, k + 2], k); "
			+ "function main():Int return freshPoint(3) + freshShape(4) + freshArray(5);";
		var reference = Frontend.compile(source), expected = new IrInterpreter(reference).run("main");
		var program = Frontend.compile(source);
		for (name in ["score", "weigh", "spread"]) {
			var form = programFunction(program, Frontend.functionName(name)).encodedBody();
			expect(form.instructionCount() > IrInliner.SmallBudget || form.blockCount() > 1,
				'$name is over the budget of a call that passes no allocation (${form.instructionCount()} instructions)');
			expect(IrInliner.allocationMaskOf(form) & 1 != 0, '$name keeps its first parameter local');
		}
		IrInliner.run(program, new IrInlineCache(), profile);
		IrVerifier.verify(program);
		var sroa = runEscapeSroa(program);
		IrVerifier.verify(program);
		for (caller in [["freshPoint", "score"], ["freshShape", "weigh"], ["freshArray", "spread"]]) {
			var fn = programFunction(program, Frontend.functionName(caller[0]));
			expect(calls(fn, Frontend.functionName(caller[1])) == 0, '${caller[0]} splices ${caller[1]}');
			expect(allocations(fn) == 0, '${caller[0]} allocates nothing once escape SRoA ran, got ${allocations(fn)}');
		}
		expect(sroa >= 3, 'escape SRoA takes apart the three fresh allocations, took $sroa');
		expect(new IrInterpreter(program).run("main") == expected, "splicing for an allocation keeps the result");
	}

	static final factories = "function ordered(i:Int, j:Int):Point { "
		+ "if (i > j) { var tmp = i; i = j; j = tmp; } return new Point(i, j); } "
		+ "function width(i:Int, j:Int):Int { var p = ordered(i, j); return p.y - p.x; } ";

	static function splicesForFreshResults(profile:TargetProfile):Void {
		var source = declarations + factories
			+ "function span(p:Point):Int return p.y - p.x; "
			+ "function chained(i:Int, j:Int):Int return span(ordered(i, j)); "
			+ "function publish(i:Int):Int { var p = ordered(i, 2); Store.kept = p; return p.x; } "
			+ "function forward(i:Int):Point return ordered(i, 2); "
			+ "function retained(i:Int):Point { var p = new Point(i, 2); if (i > 0) Store.kept = p; return p; } "
			+ "function readRetained(i:Int):Int return retained(i).x; "
			+ "function main():Int return width(3, 10) + chained(40, 5);";
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), profile);
		IrVerifier.verify(program);
		runEscapeSroa(program);
		IrVerifier.verify(program);
		for (name in ["width", "chained"]) {
			var fn = programFunction(program, Frontend.functionName(name));
			expect(calls(fn, Frontend.functionName("ordered")) == 0, '$name splices the factory ($profile)');
			expect(allocations(fn) == 0, '$name replaces the result with scalars ($profile)');
		}
		for (pair in [["publish", "ordered"], ["forward", "ordered"], ["readRetained", "retained"]])
			expect(calls(programFunction(program, Frontend.functionName(pair[0])), Frontend.functionName(pair[1])) == 1,
				'escaping result keeps the call in ${pair[0]} ($profile)');
		expect(new IrInterpreter(program).run("main") == 42, "both branches preserve field order");
	}

	static function keepsEscapingCalls():Void {
		var program = Frontend.compile(declarations + mediumHelpers
			+ "function stored(k:Int):Int { var p = new Point(k, 1); Store.kept = p; return score(p, k); } "
			+ "function returned(k:Int):Point { var p = new Point(k, 1); score(p, k); return p; } "
			+ "function twice(k:Int):Int { var p = new Point(k, 1); return score(p, k) + score(p, k + 1); } "
			+ "function wrongCase(k:Int):Int return weigh(Circle(k), k); "
			+ "function shortArray(k:Int):Int return spread([k, k], k); "
			+ "function existing(p:Point, k:Int):Int return score(p, k); "
			+ "function main():Int return stored(1) + returned(2).x + twice(3) + wrongCase(4) + shortArray(5) "
			+ "+ existing(new Point(1, 2), 6);");
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		IrVerifier.verify(program);
		for (caller in [
			["stored", "score", "an allocation stored into a static"],
			["returned", "score", "a returned allocation"],
			["twice", "score", "an allocation passed to a second call"],
			["wrongCase", "weigh", "an enum made with a constructor the callee does not read"],
			["shortArray", "spread", "an array shorter than the indices the callee reads"],
			["existing", "score", "a parameter, not a fresh allocation"]
		])
			expect(calls(programFunction(program, Frontend.functionName(caller[0])), Frontend.functionName(caller[1]))
				> 0,
				'${caller[0]} keeps its call to ${caller[1]}: ${caller[2]}');
	}

	/** A session's memo keeps the form a call splices for an allocation, and a build that changed nothing holds it. */
	static function holdsInASession():Void {
		var source = declarations + mediumHelpers
			+ "function freshPoint(k:Int):Int return score(new Point(k, k + 1), k); "
			+ "function main():Int return freshPoint(3);";
		var session = new InlinerSession(), first = Frontend.compile(source);
		session.run(first, TargetProfile.hashLink);
		var caller = Frontend.functionName("freshPoint");
		expect(calls(programFunction(first, caller), Frontend.functionName("score")) == 0,
			"a session's build splices for an allocation");
		var computed = session.computedIn(caller), again = Frontend.compile(source);
		session.run(again, TargetProfile.hashLink, new CompileOptions({checkReuse: true, keepSession: true}));
		expect(calls(programFunction(again, caller), Frontend.functionName("score")) == 0,
			"the rebuild splices for the allocation too");
		expect(session.computedIn(caller) == computed, "a rebuild that changed nothing holds the caller's memo");
	}

	static function followsResultEscapeInASession():Void {
		var session = new InlinerSession(), caller = Frontend.functionName("width"), callee = Frontend.functionName("ordered");
		function rebuild(escapes:Bool):Void {
			var source = escapes ? StringTools.replace(factories, "return new Point(i, j);",
				"var p = new Point(i, j); Store.kept = p; return p;") : factories;
			var program = Frontend.compile(declarations + source + "function main():Int return width(45, 3);");
			session.run(program, TargetProfile.hashLink, new CompileOptions({checkReuse: true, keepSession: true}));
			IrVerifier.verify(program);
			expect(calls(programFunction(program, caller), callee) == (escapes ? 1 : 0),
				"the caller follows changes to the factory's result escape");
		}
		rebuild(false);
		var computed = session.computedIn(caller);
		rebuild(false);
		expect(session.computedIn(caller) == computed, "unchanged fresh results reuse the caller");
		rebuild(true);
		rebuild(false);
	}

	static function expectMask(program:IrProgram, name:String, mask:Int, what:String):Void {
		var actual = IrArgEscapeSummary.noEscapeArgMask(programFunction(program,
			Frontend.functionName(name)).encodedBody());
		expect(actual == mask, '$name: $what: expected mask $mask, got $actual');
	}

	static function runEscapeSroa(program:IrProgram):Int {
		var objects = IrObjectTable.ofIndex(IrProgramIndex.of(program)), scratch = new IrPassScratch(), total = 0;
		program.functions = [for (fn in program.functions) {
			var body = fn.encodedBody().forEditing(scratch.bodyBuilder);
			var eliminated = IrEscapeSroa.runBody(body, objects, scratch, false);
			total += eliminated;
			eliminated > 0 ? IrFunction.ofOwnedBody(body) : fn;
		}];
		return total;
	}

	static function programFunction(program:IrProgram, name:String):IrFunction {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		throw 'Missing function $name';
	}

	static function allocations(fn:IrFunction):Int {
		var body = fn.encodedBody(), count = 0;
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.NewObject, IrOpcode.MakeEnum:
					count++;
				case IrOpcode.Call if (StringTools.startsWith(body.symbol(row).name, "__array_alloc_")):
					count++;
				default:
			}
		return count;
	}

	static function calls(fn:IrFunction, name:String):Int {
		var body = fn.encodedBody(), count = 0;
		for (row in body.rows())
			if ((body.opcode(row) == IrOpcode.Call || body.opcode(row) == IrOpcode.MethodCall)
				&& body.symbol(row).name == name)
				count++;
		return count;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
