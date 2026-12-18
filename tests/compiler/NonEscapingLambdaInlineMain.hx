import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;

/**
 * Verifies that non-escaping lambdas passed to `inline` higher-order functions (including `try/catch` helpers such as
 * `Locked.with` / `withGuard`) are devirtualized, inlined, and have their closure objects, capture environments, and
 * mutable capture cells completely elided with zero heap allocations. The functions it measures are `@:keep`: a plain
 * build inlines a function called once into its caller and prunes it after inlining, which would leave nothing to measure.
 */
class NonEscapingLambdaInlineMain {
	static final source =
		'
		class Box<T> {
			public var accesses = 0;
			final value:T;

			public function new(value:T) {
				this.value = value;
			}

			public inline function with<R>(fn:T->R):R {
				accesses++;
				return fn(value);
			}
		}

		class LockCounter {
			public var depth = 0;
			public var releases = 0;

			public function new() {}

			public inline function acquire():Void
				depth++;

			public inline function release():Void {
				depth--;
				releases++;
			}
		}

		class Guard<T> {
			public final lock = new LockCounter();
			final value:T;

			public function new(value:T) {
				this.value = value;
			}

			public inline function with<R>(fn:T->R):R {
				lock.acquire();
				try {
					var result = fn(value);
					lock.release();
					return result;
				} catch (error:haxe.Exception) {
					lock.release();
					throw error;
				}
			}
		}

		class Counter {
			public var total:Int;
			public function new(total:Int) {
				this.total = total;
			}
		}

		class Loops {
			public static inline function forEach(count:Int, fn:Int->Void):Void {
				var index = 0;
				while (index < count) {
					fn(index);
					index++;
				}
			}

			public static inline function withOffset(offset:Int, fn:Int->Int):Int
				return fn(offset + 1);
		}

		@:keep function sumWithCapture(n:Int, scale:Int):Int {
			var sum = 0;
			Loops.forEach(n, i -> sum += i * scale);
			return sum;
		}

		@:keep function directLambda(a:Int, b:Int):Int
			return ((x:Int) -> x + a)(b);

		@:keep function nestedHigherOrder(k:Int):Int
			return Loops.withOffset(10, a -> Loops.withOffset(20, b -> a + b + k));

		@:keep function boxedRead(box:Box<Counter>, extra:Int):Int
			return box.with(c -> c.total + extra);

		@:keep function guardedRead(guard:Guard<Counter>, extra:Int):Int
			return guard.with(c -> c.total + extra);

		function guardedThrow(guard:Guard<Counter>, extra:Int):Int {
			try {
				return guard.with(c -> {
					if (extra < 0)
						throw "neg";
					return c.total + extra;
				});
			} catch (e:Dynamic) {
				return -100;
			}
		}

		class CallbackHolder {
			public var fn:Void->Void;
			public function new() {}
		}

		@:keep function capturedMutableClosure():Int {
			var holder = new CallbackHolder();
			var release:Void->Int = function() return -1000;
			holder.fn = function() {
				release = function() return 42;
			};
			holder.fn();
			return release();
		}

		class IntCallbackHolder {
			public var fn:Void->Int;
			public function new() {}
		}

		inline function runConditionalWrite(cond:Bool):Int {
			var h = new IntCallbackHolder();
			if (cond)
				h.fn = function() return 7;
			var f = h.fn;
			return f != null ? f() : 11;
		}

		@:keep function conditionalHolderWrite(cond:Bool):Int
			return runConditionalWrite(cond);

		inline function runPhiEscape(cond:Bool):Int {
			var h = new IntCallbackHolder();
			var other = new IntCallbackHolder();
			h.fn = function() return 1;
			other.fn = function() return 9;
			var alias = cond ? h : other;
			alias.fn = function() return 2;
			return h.fn();
		}

		@:keep function phiEscapedHolder(cond:Bool):Int
			return runPhiEscape(cond);

		function mutateHolderInArray(arr:Array<IntCallbackHolder>):Void {
			var i = 0;
			while (i < arr.length) {
				arr[i].fn = function() return 23;
				i++;
			}
		}

		inline function runArrayEscape():Int {
			var h = new IntCallbackHolder();
			h.fn = function() return 5;
			var arr = [h];
			mutateHolderInArray(arr);
			return h.fn();
		}

		@:keep function arrayEscapedHolder():Int
			return runArrayEscape();

		function mutateHolderDirect(h:IntCallbackHolder, n:Int):Void {
			var i = 0;
			while (i < n) {
				h.fn = function() return 29;
				i++;
			}
		}

		inline function runCallEscape(n:Int):Int {
			var h = new IntCallbackHolder();
			h.fn = function() return 3;
			mutateHolderDirect(h, n);
			return h.fn();
		}

		@:keep function callEscapedHolder(n:Int):Int
			return runCallEscape(n);

		inline function runCrossBlockRead(cond:Bool, extra:Int):Int {
			var h = new IntCallbackHolder();
			h.fn = function() return extra + 13;
			if (cond)
				return h.fn();
			return extra + 1;
		}

		@:keep function crossBlockHolderRead(cond:Bool, extra:Int):Int
			return runCrossBlockRead(cond, extra);

		function main():Int {
			var box = new Box(new Counter(10));
			var guard = new Guard(new Counter(10));
			var a = sumWithCapture(5, 3); // (0+1+2+3+4)*3 = 30
			var b = directLambda(7, 8); // 15
			var c = nestedHigherOrder(5); // 11 + 21 + 5 = 37
			var d = boxedRead(box, 4); // 14, accesses=1
			var g = guardedRead(guard, 4); // 14, releases=1, depth=0
			var e = guardedThrow(guard, -1); // -100, releases=2, depth=0
			var f = guardedThrow(guard, 2); // 12, releases=3, depth=0
			var m = capturedMutableClosure(); // 42
			var c0 = conditionalHolderWrite(false); // 11
			var c1 = conditionalHolderWrite(true); // 7
			var p0 = phiEscapedHolder(false); // 1
			var p1 = phiEscapedHolder(true); // 2
			var ar = arrayEscapedHolder(); // 23
			var ce0 = callEscapedHolder(0); // 3
			var ce1 = callEscapedHolder(1); // 29
			var xb0 = crossBlockHolderRead(false, 4); // 5
			var xb1 = crossBlockHolderRead(true, 4); // 17
			if (m != 42 || c0 != 11 || c1 != 7 || p0 != 1 || p1 != 2 || ar != 23 || ce0 != 3 || ce1 != 29 || xb0 != 5 || xb1 != 17)
				return -1;
			return a + b + c + d + g + (e == -100 ? 1 : 0) + f + box.accesses + guard.lock.releases * 10 + guard.lock.depth
				+ m + c0 + c1 + p0 + p1 + ar + ce0 + ce1 + xb0 + xb1;
		}
		';

	static function countAllocations(body:IrBody):{closures:Int, callClosures:Int, newObjects:Int} {
		var closures = 0, callClosures = 0, newObjects = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						closures++;
					case IrOpcode.CallClosure:
						callClosures++;
					case IrOpcode.NewObject:
						newObjects++;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return {closures: closures, callClosures: callClosures, newObjects: newObjects};
	}

	static function findFunction(program:IrProgram, name:String):IrBody {
		for (fn in program.functions)
			if (fn.name == name)
				return fn.encodedBody();
		throw 'Missing function $name';
	}

	static function main():Void {
		for (inlining in [false, true]) {
			var session = new Compiler("stdlib");
			session.configure("non-escaping-lambda-inline", "non-escaping-lambda-inline",
				compiler.backend.BackendTargets.defines("hl"));
			session.options = new CompileOptions({
				inlining: inlining,
				checkReuse: true,
				nullSafety: [new NullSafetyRule("", Off)]
			});
			session.livePatching = false;
			session.developmentMetadata = false;
			session.update("Main.hx", source);
			var program = session.compile("Main").ir;
			IrVerifier.verify(program);

			if (inlining) {
				for (fnName in [
					"Main.sumWithCapture",
					"Main.directLambda",
					"Main.nestedHigherOrder",
					"Main.boxedRead",
					"Main.guardedRead"
				]) {
					var stats = countAllocations(findFunction(program, fnName));
					if (stats.closures != 0 || stats.callClosures != 0 || stats.newObjects != 0)
						throw 'Expected 0 closure/env allocations in $fnName, got $stats';
				}
				var crossBlockStats = countAllocations(findFunction(program, "Main.crossBlockHolderRead"));
				if (crossBlockStats.callClosures != 0)
					throw 'Expected Main.crossBlockHolderRead to devirtualize cross-block holder closure, got $crossBlockStats';
				for (fnName in [
					"Main.conditionalHolderWrite",
					"Main.phiEscapedHolder",
					"Main.arrayEscapedHolder",
					"Main.callEscapedHolder"
				]) {
					var stats = countAllocations(findFunction(program, fnName));
					if (stats.callClosures == 0)
						throw 'Expected $fnName not to devirtualize escaping/conditional holder closure, got $stats';
				}
			}

			// 30 + 15 + 37 + 14 + 14 + 1 + 12 + 1 + 30 + 0 + 42 + 11 + 7 + 1 + 2 + 23 + 3 + 29 + 5 + 17 = 294
			var got = new IrInterpreter(program).run("Main.main");
			if (got != 294)
				throw 'Expected 294 from IrInterpreter (inlining=$inlining), got $got';

			HlValidator.validate(HlLower.lower(program));

			// Warm incremental edit with --check-reuse.
			session.update("Main.hx", StringTools.replace(source, "sumWithCapture(5, 3)", "sumWithCapture(5, 4)"));
			var warmed = session.compile("Main").ir;
			IrVerifier.verify(warmed);
			if (new IrInterpreter(warmed).run("Main.main") != 304)
				throw 'Warm edit produced wrong result (inlining=$inlining)';
		}
		Sys.println("PASS: non-escaping lambda inlining and closure/environment elision");
	}
}
