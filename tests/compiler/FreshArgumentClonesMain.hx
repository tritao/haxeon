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
import compiler.ir.passes.scalars.IrFreshArgumentClones.IrParameterReads;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * The parameters a function only reads (`IrArgEscapeSummary.readOnlyArgMask`), or passes on as well (`readOrPassArgMask`), and the
 * calls that pass such a parameter a fresh allocation that stays local otherwise, redirected to a clone of the callee that takes
 * what it reads (`IrFreshArgumentClones`), so escape SRoA removes the allocation. A callee that passes the parameter on to functions
 * that only read it in turn, through a few calls, reads what they read, and its clone calls their clones. A call whose allocation
 * escapes anyway, or whose callee writes it, stores it, passes it to a closure, mutual recursion or a chain too long, goes to no
 * clone. In a session the caller's rewrite holds while the callee reads the same, and follows the callee, or a function it passes
 * the parameter on to, when it does not.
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

	/**
	 * The loop `score` runs, over `read`, a value read of a parameter, and `extra`, an integer expression run once per iteration:
	 * a body over the inliner's allocation budget, so a call of it stays a call.
	 */
	static function mix(read:String, extra:String):String
		return "var s = 0; for (i in 0...k) { s = s * 31 + " + extra + " + " + read + " * i; "
			+ "s = (s ^ (" + read + " << 3)) + (s ^ (" + read + " << 5)) - (" + read + " >> 1); "
			+ "s = s + " + read + " * 3 - (s >> 2) + (" + read + " ^ i) * 7 - (" + read + " & 255) + (" + read
			+ " | 3) * 5; "
			+ "s = s ^ (s >> 7) ^ (" + read + " * 13) ^ (" + read + " * 17); } ";

	static function main():Void {
		classifiesParameters();
		readsLocalArrays();
		for (profile in [TargetProfile.hashLink, TargetProfile.portable, TargetProfile.wasm]) {
			conditionalPublication(profile);
			redirectsCallsOfFreshAllocations(profile);
			followsCallsThatPassTheParameterOn(profile);
		}
		keepsWhatEscapes();
		recursiveCallsAndLongChains();
		followsTheCalleeInASession(true);
		followsTheCalleeInASession(false);
		followsAPassedOnCalleeInASession(true);
		followsAPassedOnCalleeInASession(false);
		storesWhatBodiesRead();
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
		expectPassMask(program, "passes", 1, "a parameter passed to a direct call");
		expectPassMask(program, "reads", 3, "two parameters only read");
		expectPassMask(program, "writes", 0, "a parameter written through");
		// A reference comparison is a call of its helper, which compares them: the shape of a caller never takes them
		// (`comparedThrough` in `keepsWhatEscapes`).
		expectPassMask(program, "comparesBoth", 3, "parameters passed to the reference comparison");
		expectMask(program, "comparesNull", 1, "a parameter compared with null");
		expectMask(program, "comparesBoth", 0, "parameters compared with each other");
		expectMask(program, "payload", 1, "an enum whose tag and payload are read");
		expectMask(program, "firstTwo", 1, "an array read at constant indices");
	}

	static function readsLocalArrays():Void {
		var source = "function get(a:Array<Int>, b:Bool):Int return b ? a[3] + a[3] : a.length; "
			+ "function relay(a:Array<Int>, b:Bool):Int return get(a,b) + a[1]; "
			+ "function local():Int { var a = new Array<Int>(64); a[3] = 5; var x = relay(a,true); "
			+ "a[3] = 7; return x + relay(a,true) + relay(a,false); } "
			+ "function short():Int return relay(new Array<Int>(2),false); "
			+ "function write(a:Array<Int>):Int { a[3] = 9; return a[3]; } "
			+ "function shared():Int { var a = new Array<Int>(4); return write(a) + get(a,true); } "
			+ "function at(a:Array<Int>, i:Int):Int return a[i]; "
			+ "function variable(i:Int):Int return at(new Array<Int>(4),i); "
			+ "function wide():Int { var a = new Array<Int>(12); "
			+ "return relay(a,true) + a[0] + a[2] + a[4] + a[5] + a[6] + a[7] + a[8]; } "
			+ "function main():Int return local() + short() + shared() + variable(1) + wide();";
		var program = Frontend.compile(source);
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		runEscapeSroa(program);
		IrVerifier.verify(program);
		var local = programFunction(program, Frontend.functionName("local"));
		expect(clonesCalled(local) == 3, "each read-only call takes the current elements");
		expect(cloneArguments(program, Frontend.functionName("relay")) == 4,
			"forwarded reads share slots for length and two distinct elements");
		expect(allocations(local) == 0, "a read-only relay leaves no array allocation");
		for (name in ["short", "shared", "variable", "wide"]) {
			var fn = programFunction(program, Frontend.functionName(name));
			expect(clonesCalled(fn) == 0 && allocations(fn) == 1, 'keep the original array in $name');
		}
		expect(new IrInterpreter(program).run("main") == 117, "a skipped out-of-bounds read must stay conditional");
	}

	static function conditionalPublication(profile:TargetProfile):Void {
		var source = declarations + readers
			+ "function nested(k:Int, enabled:Bool, save:Bool):Int { var p = new Point(k, k + 1); "
			+ "var before = score(p, k); p.x = k + 2; var after = score(p, k); "
			+ "if (enabled) { if (save) { Store.kept = p; p.y = 42; } } return p.y + before + after; } "
			+ "function later(k:Int, save:Bool):Int { var p = new Point(k, 2); "
			+ "var first = score(p, k); if (save) Store.kept = p; return first + score(p, k); } "
			+ "function earlier(k:Int, save:Bool):Int { var p = new Point(k, 3); Store.kept = p; "
			+ "var first = score(p, k); if (save) Store.kept = p; return first; } "
			+ "function main():Int return nested(1, false, true) + nested(2, true, false) + nested(3, true, true) "
			+ "+ later(2, true) + earlier(1, true);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), profile);
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		expect(clonesCalled(programFunction(program, Frontend.functionName("nested"))) == 2,
			"specialize both fresh reads");
		var later = programFunction(program, Frontend.functionName("later"));
		expect(clonesCalled(later) == 1 && calls(later, Frontend.functionName("score")) == 1,
			"only specialize the call before publication");
		expect(clonesCalled(programFunction(program, Frontend.functionName("earlier"))) == 0,
			"an earlier publication invalidates freshness");
		runEscapeSroa(program);
		IrVerifier.verify(program);
		var nested = programFunction(program, Frontend.functionName("nested"));
		var body = nested.encodedBody();
		expect(allocations(nested) == 1, "keep one allocation for the publishing path");
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), allocated = false, published = false;
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.NewObject)
					allocated = true;
				if (body.opcode(row) == IrOpcode.GlobalSet)
					published = true;
				row = body.nextRow(row);
			}
			expect(!allocated || published, "allocate only inside the inner publishing branch");
		}
		expect(new IrInterpreter(program).run("main") == expected, "field values across calls and joins");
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
			+ "function compared(k:Int):Int { var p = new Point(k, 1); return same(p, p, k); } "
			+ "function existing(p:Point, k:Int):Int return score(p, k); "
			+ "function keeps(p:Point, k:Int):Int { Store.kept = p; " + mix("p.x", "k") + "return s; } "
			+ "function relayWrites(p:Point, k:Int):Int { " + mix("p.x", "writes(p, i)") + "return s; } "
			+ "function relayStores(p:Point, k:Int):Int { " + mix("p.y", "keeps(p, i)") + "return s; } "
			+ "function relayClosure(p:Point, k:Int, f:(Point, Int) -> Int):Int { " + mix("p.x",
			"f(p, i)") + "return s; } "
			+ "function relaySame(p:Point, k:Int):Int { " + mix("p.x", "same(p, p, i)") + "return s; } "
			+ "function writtenThrough(k:Int):Int return relayWrites(new Point(k, 1), k); "
			+ "function storedThrough(k:Int):Int return relayStores(new Point(k, 2), k); "
			+ "function closureThrough(k:Int):Int return relayClosure(new Point(k, 3), k, score); "
			+ "function comparedThrough(k:Int):Int return relaySame(new Point(k, 4), k); "
			+ "function main():Int return stored(1) + returned(2).x + written(3) + compared(5) "
			+ "+ existing(new Point(1, 2), 6) + writtenThrough(7) + storedThrough(8) + closureThrough(9) + comparedThrough(10);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		for (caller in [
			["stored", "score", "an allocation stored into a static"],
			["returned", "score", "a returned allocation"],
			["written", "writes", "a callee that writes the object"],
			["writtenThrough", "relayWrites", "a callee that passes the object to one that writes it"],
			["storedThrough", "relayStores", "a callee that passes the object to one that stores it"],
			["closureThrough", "relayClosure", "a callee that passes the object to a closure"],
			[
				"comparedThrough",
				"relaySame",
				"a callee that passes the object to one that compares it with another reference"
			],
			["compared", "same", "a callee that compares the object with another reference"],
			["existing", "score", "a parameter, not a fresh allocation"]
		]) {
			// The inliner may splice a callee that writes the object (`IrArgEscapeSummary.noEscapeArgMask`); none goes to a clone.
			var fn = programFunction(program, Frontend.functionName(caller[0]));
			expect(clonesCalled(fn) == 0, '${caller[0]} calls no clone of ${caller[1]}: ${caller[2]}');
		}
		expect(new IrInterpreter(program).run("main") == expected, "the calls kept keep the result");
	}

	/** Helpers that read their first parameter and pass it on to helpers that only read it, one or two calls deep. */
	static final relays = "function relay(p:Point, k:Int):Int { " + mix("p.x", "score(p, i)") + "return s; } "
		+ "function relayTwice(p:Point, k:Int):Int { " + mix("p.y", "relay(p, i)") + "return s; } "
		+ "function relayShape(s:Shape, k:Int):Int { var r = switch s { case Circle(radius): radius; default: 1; }; "
		+ "var t = 0; for (i in 0...k) t = t * 31 + weigh(s, i) + r * i - (t >> 3) + (r ^ i) * 7 - (t & 255) + (r | 3) * 5 "
		+ "+ (t ^ (r << 3)) - (r >> 1) + (t ^ (i * 13)) + r * r * 17; return t; } "
		+ "function relayOnly(s:Shape, k:Int):Int { var t = 0; for (i in 0...k) t = t * 31 + weigh(s, i) * i - (t >> 3) "
		+ "+ (t ^ i) * 7 - (t & 255) + (i | 3) * 5 + (t ^ (i << 3)) - (i >> 1) + (t ^ (i * 13)) + i * i * 17; return t; } "
		+ "function both(p:Point, q:Point, k:Int):Int { " + mix("p.x", "q.y") + "return s; } "
		+ "function twice(p:Point, k:Int):Int { " + mix("p.y", "both(p, p, i)") + "return s; } "
		+ "function guarded(p:Null<Point>, k:Int):Int { if (p == null) return -1; " + mix("p.y", "score(p, i)")
		+ "return s; } ";

	/**
	 * A fresh allocation passed to a callee that reads it and passes it on to helpers that only read it: the call goes to a clone
	 * that takes what the callee and the helpers read, which calls the helpers' clones, and escape SRoA removes the allocation.
	 */
	static function followsCallsThatPassTheParameterOn(profile:TargetProfile):Void {
		var source = declarations + readers + relays
			+ "function freshRelay(k:Int):Int return relay(new Point(k, k + 1), k); "
			+ "function freshRelayTwice(k:Int):Int return relayTwice(new Point(k + 2, k), k); "
			+ "function freshPasses(k:Int):Int return passes(new Point3(k, k + 5, k + 6), k); "
			+ "function freshRelayShape(k:Int):Int return relayShape(Rect(k, k + 3), k) + relayShape(Circle(k), k + 1); "
			+ "function freshRelayOnly(k:Int):Int return relayOnly(Circle(k + 4), k); "
			+ "function freshTwice(k:Int):Int return twice(new Point(k, k * 2), k); "
			+ "function freshGuarded(k:Int):Int return guarded(new Point(k, 3), k); "
			+ "function main():Int return freshRelay(3) + freshRelayTwice(4) + freshPasses(5) + freshRelayShape(6) "
			+ "+ freshRelayOnly(7) + freshTwice(8) + freshGuarded(9) + guarded(null, 2) + relay(new Point(1, 2), 3);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), profile);
		IrVerifier.verify(program);
		var redirected = [
			["freshRelay", "relay"],
			["freshRelayTwice", "relayTwice"],
			["freshPasses", "passes"],
			["freshRelayShape", "relayShape"],
			["freshRelayOnly", "relayOnly"],
			["freshTwice", "twice"],
			["freshGuarded", "guarded"]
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
			expect(calls(fn, Frontend.functionName(caller[1])) == 0,
				'${caller[0]} no longer calls ${caller[1]} ($profile)');
			expect(clonesCalled(fn) > 0, '${caller[0]} calls a clone of ${caller[1]} ($profile)');
			expect(allocations(fn) == 0,
				'${caller[0]} allocates nothing once escape SRoA ran, got ${allocations(fn)} ($profile)');
		}
		// Each clone calls the clones of the helpers its callee passes the parameter on to, never the helpers themselves.
		for (pair in [
			["relay", "score"],
			["relayTwice", "relay"],
			["passes", "score"],
			["relayShape", "weigh"],
			["relayOnly", "weigh"],
			["twice", "both"],
			["guarded", "score"]
		]) {
			var clone = onlyCloneOf(program, Frontend.functionName(pair[0]));
			expect(calls(clone, Frontend.functionName(pair[1])) == 0 && clonesCalled(clone) > 0,
				'the clone of ${pair[0]} calls a clone of ${pair[1]} ($profile)');
		}
		// `relay` reads x and passes the point to `score`, which reads x and y: its clone takes both, and k.
		var relayClone = cloneArguments(program, Frontend.functionName("relay"));
		expect(relayClone == 3, 'the clone of relay takes x, y and k, took $relayClone');
		// `twice` passes its point for both parameters of `both`, which reads x of one and y of the other.
		var bothClone = cloneArguments(program, Frontend.functionName("both"));
		expect(bothClone == 3, 'the clone of both takes x, y and k, took $bothClone');
		expect(clonesOf(program, Frontend.functionName("relayShape")) == 1,
			"one clone of relayShape serves both constructors");
		expect(new IrInterpreter(program).run("main") == expected, 'the clones keep the result ($profile)');
	}

	/**
	 * A self-call forwarding the same parameter reads the same fields. Swaps, mutual recursion and chains beyond
	 * the forwarding budget still keep their allocations.
	 */
	static function recursiveCallsAndLongChains():Void {
		var chain = new StringBuf();
		// chain1 -> chain2 -> chain3 -> chain4 -> chain5 -> score: five calls from chain1, four from chain2.
		for (link in 1...6)
			chain.add('function chain$link(p:Point, k:Int):Int { '
				+ mix(link % 2 == 0 ? "p.x" : "p.y",
				link == 5 ? "score(p, i)" : 'chain${link + 1}(p, i)') + "return s; } ");
		var source = declarations + readers + chain.toString()
			+ "function walk(p:Point, k:Int):Int { if (k <= 0) return p.x; " + mix("p.x",
			"walk(p, i - 1)") + "return s; } "
			+ "function swap(p:Point, q:Point, k:Int):Int { if (k <= 0) return p.x; return swap(q, p, k - 1) + q.y; } "
			+ "function duplicate(p:Point, q:Point, k:Int):Int { q.x += 1; if (k <= 0) return p.x; "
			+ "return duplicate(p, p, k - 1) + p.x; } "
			+ "function freshDuplicate(k:Int):Int return duplicate(new Point(k, 1), new Point(2, k), k); "
			+ "function freshSwap(k:Int):Int return swap(new Point(k, 1), new Point(2, k), k); "
			+ "function ping(p:Point, k:Int):Int { if (k <= 0) return p.y; " + mix("p.y",
			"pong(p, k - 1)") + "return s; } "
			+ "function pong(p:Point, k:Int):Int { if (k <= 0) return p.x; " + mix("p.x",
			"ping(p, k - 1)") + "return s; } "
			+ "function freshWalk(k:Int):Int return walk(new Point(k, 1), k); "
			+ "function freshPing(k:Int):Int return ping(new Point(k, 2), k); "
			+ "function freshPong(k:Int):Int return pong(new Point(k, 3), k); "
			+ "function freshChain1(k:Int):Int return chain1(new Point(k, 4), k); "
			+ "function freshChain2(k:Int):Int return chain2(new Point(k, 5), k); "
			+ "function main():Int return freshDuplicate(2) + freshSwap(1) + freshWalk(2) + freshPing(3) "
			+ "+ freshPong(3) + freshChain1(2) + freshChain2(2);";
		var expected = new IrInterpreter(Frontend.compile(source)).run("main");
		var program = Frontend.compile(source);
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		program.functions = IrFunctionStages.apply(IrFreshArgumentClones.STAGE, pass(program), program.functions);
		IrVerifier.verify(program);
		for (caller in [
			["freshSwap", "a recursive call exchanging two arguments"],
			["freshDuplicate", "a recursive call also forwarding the object to a writable parameter"],
			["freshPing", "a callee that passes the object around a cycle of two functions"],
			["freshPong", "the other function of that cycle"],
			["freshChain1", "a chain of five calls"]
		])
			expect(clonesCalled(programFunction(program, Frontend.functionName(caller[0]))) == 0,
				'${caller[0]} calls no clone: ${caller[1]}');
		var walk = onlyCloneOf(program, Frontend.functionName("walk"));
		expect(calls(walk, walk.name) == 1, "the recursive call reuses the same scalar clone");
		runEscapeSroa(program);
		IrVerifier.verify(program);
		expect(allocations(programFunction(program, Frontend.functionName("freshWalk"))) == 0,
			"the fresh argument of a read-only recursive call is eliminated");
		expect(clonesCalled(programFunction(program, Frontend.functionName("freshChain2"))) == 1,
			"freshChain2 calls a clone: a chain of four calls");
		for (link in 2...6)
			expect(clonesOf(program, Frontend.functionName('chain$link')) == 1, 'a clone of chain$link');
		expect(new IrInterpreter(program).run("main") == expected, "cycles and chains keep the result");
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
		var recurse = "s += measure(p, i);";
		var recursive = compiled("y", recurse);
		rebuild(recursive, "y", recurse);
		var self = onlyCloneOf(recursive, callee);
		expect(calls(self, self.name) == 1, "the edited clone calls itself");
		rebuild(compiled("y", recurse), "y", recurse);
		expect(memos.rewrites == 0, "an unchanged recursive clone is reusable");
	}

	/**
	 * A caller whose callee passes the object on to a function that changes what it reads: the callee's body stays as it was, but
	 * its clone passes the inner clone other values, so the clone is made again, and the result follows the inner function.
	 */
	static function followsAPassedOnCalleeInASession(checks:Bool):Void {
		var inner = "function measure(p:Point, k:Int):Int { var s = 0; for (i in 0...k) { "
			+ "s = s * 31 + p.FIELD * i + k; s = (s ^ (p.FIELD << 3)) + (s ^ (p.FIELD << 5)) - (p.FIELD >> 1); "
			+ "s = s + p.FIELD * 3 - (s >> 2) + (p.FIELD ^ i) * 7 - (p.FIELD & 255) + (p.FIELD | 3) * 5; "
			+ "s = s ^ (s >> 7) ^ (p.FIELD * 13) ^ (p.FIELD * 17); WRITE } return s; } ";
		var outer = "function relay(p:Point, k:Int):Int { " + mix("p.x", "measure(p, i) + p.y") + "return s; } ";
		function source(field:String, write:String):String
			return declarations + StringTools.replace(StringTools.replace(inner, "FIELD", field), "WRITE",
				write) + outer
				+ "function fresh(k:Int):Int return relay(new Point(k, k + 7), k); "
				+ "function main():Int return fresh(3);";
		function rebuild(field:String, write:String):IrProgram {
			var program = Frontend.compile(source(field, write));
			IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
			FreshArgumentClonesMain.build(program, checks);
			var expected = new IrInterpreter(Frontend.compile(source(field, write))).run("main");
			expect(new IrInterpreter(program).run("main") == expected,
				'the build keeps the result (the inner function reads $field, writes "$write")');
			return program;
		}
		var caller = Frontend.functionName("fresh"),
			callee = Frontend.functionName("relay"),
			innermost = Frontend.functionName("measure");
		var first = rebuild("y", "");
		expect(clonesCalled(programFunction(first, caller)) == 1, "the session's first build redirects the call");
		expect(clonesCalled(onlyCloneOf(first, callee)) == 1, "the callee's clone calls the inner function's clone");
		var computed = memos.rewrites;
		rebuild("y", "");
		expect(memos.rewrites == 0,
			'a build that changed nothing rewrites nothing, rewrote ${memos.rewrites} of $computed');
		// The inner function reads x instead of y: the callee reads both either way, but its clone passes the inner clone x now.
		var widened = rebuild("x", "");
		var clone = cloneArguments(widened, innermost);
		expect(clone == 2, 'an inner function that reads only x and k takes two arguments in its clone, took $clone');
		var written = rebuild("y", "p.y = s;");
		var fn = programFunction(written, caller);
		expect(clonesCalled(fn) == 0 && calls(fn, callee) == 1,
			"an inner function that writes the object keeps the call");
		var again = rebuild("y", "");
		expect(clonesCalled(programFunction(again, caller)) == 1,
			"an inner function that reads again gets the call back");
		// The inner body changes but reads the same: the clones follow the body.
		var edited = rebuild("y", "s = s + k;");
		expect(clonesCalled(programFunction(edited, caller)) == 1,
			"an inner function that reads the same keeps the clones");
	}

	/**
	 * What a session keeps of each body (`IrFreshArgumentClones.READS`) reads back from a query store as it was written: an object's
	 * fields by name, an enum's constructors and payload fields, their types through the store's identities, and the calls a body
	 * passes a parameter on to.
	 */
	static function storesWhatBodiesRead():Void {
		var program = Frontend.compile(declarations + readers + relays
			+ "function arrayReads(a:Array<Int>, k:Int):Int { " + mix("a[2]", "a.length") + "return s; } "
			+ "function fresh(k:Int):Int return relay(new Point(k, 1), k) + relayShape(Rect(k, 2), k) + twice(new Point(k, 3), k); "
			+ "function main():Int return fresh(3) + arrayReads(new Array<Int>(5), 3);");
		IrInliner.run(program, new IrInlineCache(), TargetProfile.hashLink);
		build(program, false);
		var kept = IrFreshArgumentClones.READS.of(memos), records:Array<IrParameterReads> = [];
		for (fn in program.functions) {
			var reads = kept.of(fn);
			if (reads != null && reads.arity >= 0)
				records.push(reads);
		}
		var enums = 0, arrays = 0, passing = 0;
		for (reads in records) {
			if (reads.callees.length > 0)
				passing++;
			var entry = 0;
			while (entry < reads.parameters.length) {
				switch compiler.ir.model.IrTypeIds.type(reads.parameters[entry + 1]) {
					case Enum(_): enums++;
					case Array(_): arrays++;
					default:
				}
				entry += IrParameterReads.STRIDE;
			}
		}
		expect(arrays > 0, "the session keeps array reads");
		expect(enums > 0 && passing > 0,
			'the session keeps what bodies read of enums ($enums) and the calls they pass on to ($passing)');
		var table = new compiler.ir.codec.IrFunctionTable(),
			output = @:privateAccess new compiler.query.QueryStore.QueryStoreWriter();
		for (reads in records)
			IrParameterReads.write(reads, table, output);
		var input =
			@:privateAccess compiler.query.QueryStore.QueryStoreReader.open(@:privateAccess output.finish([]).bytes());
		if (input == null)
			throw "a store of what bodies read does not open";
		@:privateAccess table.reading =
			compiler.ir.codec.IrIdentities.IrIdentityReader.of(@:privateAccess table.identities().toBytes());
		for (reads in records)
			expect(IrParameterReads.same(IrParameterReads.read(table, input), reads),
				"what a body reads reads back from a store as it was written");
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

	static function expectPassMask(program:IrProgram, name:String, mask:Int, what:String):Void {
		var actual = IrArgEscapeSummary.readOrPassArgMask(programFunction(program,
			Frontend.functionName(name)).encodedBody());
		expect(actual == mask, '$name: $what: expected pass mask $mask, got $actual');
	}

	static function runEscapeSroa(program:IrProgram):Int {
		var objects = objectsOf(program), scratch = new IrPassScratch(), total = 0;
		program.functions = [for (fn in program.functions) {
			var body = fn.encodedBody().forEditing(scratch.bodyBuilder);
			var before = body.edits;
			var eliminated = IrEscapeSroa.runBody(body, objects, scratch, false);
			total += eliminated;
			body.edits != before ? IrFunction.ofOwnedBody(body) : fn;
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

	/** The one clone of `name`. */
	static function onlyCloneOf(program:IrProgram, name:String):IrFunction {
		var found:Null<IrFunction> = null;
		for (fn in program.functions)
			if (IrFreshArgumentClones.originalName(fn.name) == name) {
				if (found != null)
					throw 'More than one clone of $name';
				found = fn;
			}
		if (found == null)
			throw 'No clone of $name';
		return found;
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
				case IrOpcode.Call if (body.symbol(row).hasFlag(compiler.ir.model.IrSymbol.FLAG_ALLOCATES_ARRAY)):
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
