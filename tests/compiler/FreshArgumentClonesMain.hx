import compiler.Frontend;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.passes.inlining.IrInliner;
import compiler.ir.passes.inlining.IrInliner.IrInlineCache;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.passes.scalars.IrFreshArgumentClones;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * The parameters a function only reads (`IrArgEscapeSummary.readOnlyArgMask`), and the calls that pass such a parameter a fresh
 * allocation that stays local otherwise, redirected to a clone of the callee that takes what it reads (`IrFreshArgumentClones`), so
 * escape SRoA removes the allocation; a call whose allocation escapes anyway, or whose callee writes or passes it on, goes to no
 * clone. In a session the caller's rewrite holds while the callee reads the same, and follows the callee when it does not.
 */
class FreshArgumentClonesMain {
	static final declarations = "class Point { public var x:Int; public var y:Int; "
		+ "public function new(x:Int, y:Int) { this.x = x; this.y = y; } } "
		+ "class Point3 extends Point { public var z:Int; public function new(x:Int, y:Int, z:Int) { super(x, y); this.z = z; } } "
		+ "class Store { public static var kept:Null<Point> = null; } "
		+ "enum Shape { Circle(radius:Int); Rect(width:Int, height:Int); } ";

	/** Helpers over the inliner's allocation budget (`IrInliner.AllocationBudget`) that only read their first parameter. */
	static final readers = "function score(p:Point, k:Int):Int { var s = 0; for (i in 0...k) { "
		+ "s = s * 31 + p.x * i + p.y; s = (s ^ (p.x << 3)) + (s ^ (p.y << 5)) - (p.x >> 1); "
		+ "s = s + p.x * p.y - (s >> 2) + (p.y ^ i) * 7 - (p.x & 255) + (p.y | 3) * 5; "
		+ "s = s ^ (s >> 7) ^ (p.x * 13) ^ (p.y * 17); } return s + p.x - p.y; } "
		+ "function scoreOrNull(p:Null<Point>, k:Int):Int { if (p == null) return -1; var s = k; for (i in 0...k) { "
		+ "s = s * 31 + p.x * i + p.y; s = (s ^ (p.x << 3)) + (s ^ (p.y << 5)) - (p.x >> 1); "
		+ "s = s + p.x * p.y - (s >> 2) + (p.y ^ i) * 7 - (p.x & 255) + (p.y | 3) * 5; "
		+ "s = s ^ (s >> 7) ^ (p.x * 13) ^ (p.y * 17); } return s; } "
		+ "function weigh(s:Shape, k:Int):Int { var t = 0; for (i in 0...k) { t += switch s { "
		+ "case Circle(r): r * i + (r ^ i) * 3 - (r << 2) + (t >> 3) + r * r * 7 - (i << 4) + (r & 15) * 9; "
		+ "case Rect(w, h): w * h + i * w - (h << 3) + (t >> 2) + (w ^ h) * 11 - (w & 7) + (h | 5) * 13; }; "
		+ "t = t ^ (t >> 5) ^ (i * 31); } return t; } "
		+ "function writes(p:Point, k:Int):Int { for (i in 0...k) { p.x = p.x * 31 + i; p.y = (p.y ^ (p.x << 3)) - i; "
		+ "p.x = p.x + p.y * 7 - (p.x >> 2) + (p.y & 255) * 5; p.y = p.y ^ (p.x >> 7) ^ (i * 13); } return p.x + p.y; } "
		+ "function passes(p:Point, k:Int):Int { var s = 0; for (i in 0...k) { s = s * 31 + score(p, i) + p.x; "
		+ "s = (s ^ (p.x << 3)) + (s ^ (p.y << 5)) - (p.x >> 1) + p.x * p.y - (s >> 2) + (p.y ^ i) * 7; "
		+ "s = s ^ (s >> 7) ^ (p.x * 13) ^ (p.y * 17) + (p.y | 3) * 5 - (p.x & 255); } return s; } "
		+ "function same(p:Point, q:Point, k:Int):Int { var s = 0; for (i in 0...k) { s = s * 31 + p.x * i + q.y; "
		+ "s = (s ^ (p.x << 3)) + (s ^ (q.y << 5)) - (p.x >> 1) + p.x * q.y - (s >> 2) + (q.y ^ i) * 7; "
		+ "s = s ^ (s >> 7) ^ (p.x * 13) ^ (q.y * 17) + (q.y | 3) * 5 - (p.x & 255); } return p == q ? s : -s; } ";

	static function main():Void {
		classifiesParameters();
		for (profile in [TargetProfile.hashLink, TargetProfile.portable, TargetProfile.wasm])
			redirectsCallsOfFreshAllocations(profile);
		keepsWhatEscapes();
		followsTheCalleeInASession(true);
		followsTheCalleeInASession(false);
		Sys.println("PASS: calls that pass a fresh local allocation to a function that only reads it go to a clone that takes what "
			+ "it reads, and escape SRoA removes the allocation");
	}

	static function classifiesParameters():Void {
		var program = Frontend.compile(declarations
			+ "function reads(p:Point, q:Point):Int return p.x + q.y; "
			+ "function writes(p:Point, v:Int):Int { p.x = v; return p.y; } "
			+ "function passes(p:Point):Int return reads(p, p) + 1; "
			+ "function comparesNull(p:Null<Point>):Bool return p == null; "
			+ "function comparesBoth(p:Point, q:Point):Bool return p == q; "
			+ "function payload(s:Shape):Int return switch s { case Rect(w, h): w * h; default: 0; }; "
			+ "function firstTwo(a:Array<Int>):Int return a[0] + a[1]; "
			+ "function main():Int return 0;");
		expectMask(program, "reads", 3, "two parameters only read");
		expectMask(program, "writes", 0, "a parameter written through");
		expectMask(program, "passes", 0, "a parameter passed to a call");
		expectMask(program, "comparesNull", 1, "a parameter compared with null");
		expectMask(program, "comparesBoth", 0, "parameters compared with each other");
		expectMask(program, "payload", 1, "an enum whose tag and payload are read");
		expectMask(program, "firstTwo", 0, "an array, which may be written through elsewhere");
	}

	static final callers = "function freshPoint(k:Int):Int { var p = new Point(k, k + 1); p.y = p.y * 2; "
		+ "return score(p, k) + score(p, k + 1) + p.x; } "
		+ "function freshSubclass(k:Int):Int return score(new Point3(k, k + 2, k + 3), k); "
		+ "function freshOrNull(k:Int):Int return scoreOrNull(new Point(k, 5), k); "
		+ "function freshCircle(k:Int):Int return weigh(Circle(k), k); "
		+ "function freshRect(k:Int):Int return weigh(Rect(k, k + 2), k + 1); ";

	static function redirectsCallsOfFreshAllocations(profile:TargetProfile):Void {
		var source = declarations + readers + callers
			+ "function main():Int return freshPoint(3) + freshSubclass(4) + freshOrNull(5) + freshCircle(6) + freshRect(7) "
			+ "+ scoreOrNull(null, 2);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), profile);
		IrVerifier.verify(program);
		var redirected = [
			["freshPoint", "score"],
			["freshSubclass", "score"],
			["freshOrNull", "scoreOrNull"],
			["freshCircle", "weigh"],
			["freshRect", "weigh"]
		];
		for (caller in redirected)
			expect(calls(programFunction(program, Frontend.functionName(caller[0])), Frontend.functionName(caller[1]))
				> 0, '${caller[0]} still calls ${caller[1]} after the inliner (over its allocation budget)');
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		runEscapeSroa(program);
		IrVerifier.verify(program);
		for (caller in redirected) {
			var fn = programFunction(program, Frontend.functionName(caller[0]));
			expect(calls(fn, Frontend.functionName(caller[1])) == 0, '${caller[0]} no longer calls ${caller[1]}');
			expect(clonesCalled(fn) > 0, '${caller[0]} calls a clone of ${caller[1]}');
			expect(allocations(fn) == 0, '${caller[0]} allocates nothing once escape SRoA ran, got ${allocations(fn)}');
		}
		// One clone of `weigh` serves both constructors, one of `score` the class and its subclass.
		expect(clonesOf(program, Frontend.functionName("weigh")) == 1, "one clone of weigh");
		expect(clonesOf(program, Frontend.functionName("score")) == 1, "one clone of score");
		expect(new IrInterpreter(program).run("main") == expected, 'the clones keep the result ($profile)');
	}

	static function keepsWhatEscapes():Void {
		var source = declarations + readers
			+ "function stored(k:Int):Int { var p = new Point(k, 1); Store.kept = p; return score(p, k); } "
			+ "function returned(k:Int):Point { var p = new Point(k, 1); score(p, k); return p; } "
			+ "function written(k:Int):Int return writes(new Point(k, 1), k); "
			+ "function passedOn(k:Int):Int return passes(new Point(k, 1), k); "
			+ "function compared(k:Int):Int { var p = new Point(k, 1); return same(p, p, k); } "
			+ "function existing(p:Point, k:Int):Int return score(p, k); "
			+ "function main():Int return stored(1) + returned(2).x + written(3) + passedOn(4) + compared(5) "
			+ "+ existing(new Point(1, 2), 6);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		for (caller in [
			["stored", "score", "an allocation stored into a static"],
			["returned", "score", "a returned allocation"],
			["written", "writes", "a callee that writes the object"],
			["passedOn", "passes", "a callee that passes the object to another call"],
			["compared", "same", "a callee that compares the object with another reference"],
			["existing", "score", "a parameter, not a fresh allocation"]
		]) {
			// The inliner may splice a callee that writes the object (`IrArgEscapeSummary.noEscapeArgMask`); none goes to a clone.
			var fn = programFunction(program, Frontend.functionName(caller[0]));
			expect(clonesCalled(fn) == 0, '${caller[0]} calls no clone of ${caller[1]}: ${caller[2]}');
		}
		expect(new IrInterpreter(program).run("main") == expected, "the calls kept keep the result");
	}

	static final database = new QueryDatabase();

	static final memos = new IrStageMemos(database,
		database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)),
		database.registerTable(new compiler.ir.codec.IrFunctionTable()),
		compiler.ir.pipeline.IrPipeline.memoDeclarations());

	/**
	 * One build of the stage in the session. With `checks` (`--check-reuse`) a memo reused is computed again and compared; without,
	 * a build that changes few functions takes the stage's fast path (`IrFreshArgumentClones.factsUnchanged`).
	 */
	static function build(program:IrProgram, checks:Bool):Array<IrFunction> {
		for (fn in program.functions) {
			fn.encodedBody();
			fn.freezeBody();
		}
		var input = program.functions.copy();
		database.newRevision(true);
		memos.startBuild(input, checks);
		var output = IrFunctionStages.run(IrFreshArgumentClones.STAGE,
			new IrFreshArgumentClones(program.objects, objectsOf(program), new IrPassScratch(), memos), input, memos);
		program.functions = output;
		IrVerifier.verify(program);
		return output;
	}

	/**
	 * The caller's memo holds while the callee reads the same of the object; a callee that reads another field changes the clone and
	 * the caller's reads; one that writes the object leaves the call as it is.
	 */
	static function followsTheCalleeInASession(checks:Bool):Void {
		var reader = "function measure(p:Point, k:Int):Int { var s = 0; for (i in 0...k) { "
			+ "s = s * 31 + p.FIELD * i + p.x; s = (s ^ (p.x << 3)) + (s ^ (p.FIELD << 5)) - (p.x >> 1); "
			+ "s = s + p.x * p.FIELD - (s >> 2) + (p.FIELD ^ i) * 7 - (p.x & 255) + (p.FIELD | 3) * 5; "
			+ "s = s ^ (s >> 7) ^ (p.x * 13) ^ (p.FIELD * 17); WRITE } return s; } ";
		function source(field:String, write:String):String
			return declarations + StringTools.replace(StringTools.replace(reader, "FIELD", field), "WRITE", write)
				+ "function fresh(k:Int):Int return measure(new Point(k, k + 1), k); "
				+ "function main():Int return fresh(3);";
		function compiled(field:String, write:String):IrProgram {
			var program = Frontend.compile(source(field, write));
			IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
			return program;
		}
		function rebuild(program:IrProgram, field:String, write:String):Void {
			FreshArgumentClonesMain.build(program, checks);
			var expected = new IrInterpreter(Frontend.compile(source(field, write))).run("main");
			expect(new IrInterpreter(program).run("main") == expected,
				'the build keeps the result (reads $field, writes "$write")');
		}
		var caller = Frontend.functionName("fresh"), callee = Frontend.functionName("measure");
		var first = compiled("y", "");
		rebuild(first, "y", "");
		expect(clonesCalled(programFunction(first, caller)) == 1, "the session's first build redirects the call");
		var computed = memos.rewrites;
		rebuild(compiled("y", ""), "y", "");
		expect(memos.rewrites == 0,
			'a build that changed nothing rewrites nothing, rewrote ${memos.rewrites} of $computed');
		var widened = compiled("x", "");
		rebuild(widened, "x", "");
		var clone = cloneArguments(widened, callee);
		expect(clone == 2, 'a callee that reads only x and k takes two arguments in its clone, took $clone');
		var written = compiled("y", "p.y = s;");
		rebuild(written, "y", "p.y = s;");
		var fn = programFunction(written, caller);
		expect(clonesCalled(fn) == 0 && calls(fn, callee) == 1, "a callee that writes the object keeps the call");
		var again = compiled("y", "");
		rebuild(again, "y", "");
		expect(clonesCalled(programFunction(again, caller)) == 1, "a callee that reads again gets the call back");
		// The callee's body changes but it reads the same of the object: the caller's memo holds, the clone follows the body.
		var edited = compiled("y", "s = s + k;");
		rebuild(edited, "y", "s = s + k;");
		expect(clonesCalled(programFunction(edited, caller)) == 1, "a callee that reads the same keeps its clone");
	}

	static function pass(program:IrProgram):IrFreshArgumentClones
		return new IrFreshArgumentClones(program.objects, objectsOf(program), new IrPassScratch());

	static function objectsOf(program:IrProgram):IrObjectTable
		return IrObjectTable.ofIndex(IrProgramIndex.of(program));

	static function expectMask(program:IrProgram, name:String, mask:Int, what:String):Void {
		var actual = IrArgEscapeSummary.readOnlyArgMask(programFunction(program,
			Frontend.functionName(name)).encodedBody());
		expect(actual == mask, '$name: $what: expected mask $mask, got $actual');
	}

	static function runEscapeSroa(program:IrProgram):Int {
		var objects = objectsOf(program), scratch = new IrPassScratch(), total = 0;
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

	/** How many functions of `program` are clones of `name`. */
	static function clonesOf(program:IrProgram, name:String):Int {
		var count = 0;
		for (fn in program.functions)
			if (IrFreshArgumentClones.originalName(fn.name) == name)
				count++;
		return count;
	}

	/** How many arguments the one clone of `name` takes. */
	static function cloneArguments(program:IrProgram, name:String):Int {
		for (fn in program.functions)
			if (IrFreshArgumentClones.originalName(fn.name) == name)
				return fn.arguments.length;
		throw 'No clone of $name';
	}

	static function allocations(fn:IrFunction):Int {
		var body = fn.encodedBody(), count = 0;
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.NewObject, IrOpcode.MakeEnum:
					count++;
				default:
			}
		return count;
	}

	static function clonesCalled(fn:IrFunction):Int {
		var body = fn.encodedBody(), count = 0;
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.Call && IrFreshArgumentClones.originalName(body.symbol(row).name) != null)
				count++;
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
