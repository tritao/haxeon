import std.fs.Files;
import std.text.StringBuilder;

/**
 * Deterministic, seeded cross-target differential fuzzer program generator.
 *
 * Generates valid, strict-null-safe, strictly terminating Haxeon programs exercising:
 * - value `struct`s (nested structs, copy semantics, arrays of structs, in-place nested field writes,
 *   Dynamic boxing/unboxing, equality, `@:noGc` methods)
 * - nullable scalars (`Null<Int>`, `Null<Float>`, `Null<Bool>`), `??`, loop-carried nullable phis,
 *   nullable arrays, optional arguments & forwarding
 * - closures & higher-order functions (mutable scalar/nullable/struct captures, nested closures,
 *   generic callbacks, nullable callables, bound methods, captures mutated before `throw`)
 * - control flow & exceptions (`try`/`catch`, `defer` cleanup, multi-level rethrow, locals written in `try`
 *   and read in `catch`, bounded nested loops with `break`/`continue` across `try`/`defer`,
 *   `switch` on `Int`/`String`/`Enum`/`Null<Enum>`, tail-recursive functions with scalar & struct accumulators
 *   and conditional `throw`)
 * - enums with payloads & exhaustive pattern matching (recursive algebraic + generic enums, nested patterns,
 *   guards, structural equality)
 * - arrays (`Array<Int>`, `Array<Float>`, `Array<String>`, `Array<Vec2>`, `Array<Frame>`, `Array<Dynamic>`,
 *   randomized pipelines of `push`/`pop`/`unshift`/`shift`/`insert`/`splice`/`slice`/`map`/`filter`/`sort`/`reverse`,
 *   aliased growth, and caught out-of-bounds reads)
 * - classes, multi-level inheritance, interfaces (implemented by both classes and value structs),
 *   virtual/monomorphic dispatch, generics, runtime type tests (`is`), and `@:noGc` helper functions
 * - `Int64`, `UInt32`, `UInt64` arithmetic, shifts (`<<`, `>>`, `>>>`, `Int64.shl`/`shr`/`ushr`),
 *   unsigned division/modulo/comparisons (including provably non-negative `Int`/`Int64` division & modulo),
 *   signed/unsigned boundary values, and `Int64`/`UInt32` in structs and arrays
 * - UTF-8 multi-byte `String` (ASCII, accented, CJK, emoji) & `Bytes`/`BytesBuffer` operations
 *   (`byteLength`, `codePointCount`, `utf8Bytes`, `find`/`findLast`/`slice`, `split`/`join`, `StringBuilder`,
 *   `Bytes.alloc`, `get`/`set`, `getUInt16`/`setUInt16`, `getInt32`/`setInt32`, `getInt64`/`setInt64`,
 *   `getDouble`/`setDouble`, `sub`, `blit`, `compare`, `Bytes.view`, UTF-8 round-trip)
 * - `Map` mutation & iteration (`Map<String, Int>`, `Map<Int, Vec2>`, `Map<Int, Null<Int>>`) with
 *   sorted-key deterministic checksums across `set`/`get`/`exists`/`remove`/overwrite/`copy`/`clear`
 * - deep nested `try`/`catch`/`defer` + loop `break`/`continue` + multi-frame exception unwinding verifying
 *   exact LIFO `defer` execution traces across normal return, early return, `break`, `continue`, and rethrow
 *
 * Usage:
 *   CrossTargetFuzzMain --seed <N> --count <K> --out-dir <DIR>
 *   CrossTargetFuzzMain --seed <N> --single <FILE>
 */
private class Rng {
	var state:Int;

	public function new(seed:Int) {
		var mixed = (seed ^ 0x5A3C96E1) & 0x7FFFFFFF;
		if (mixed == 0)
			mixed = 0x13579BDF;
		state = mixed;
		for (_ in 0...6)
			nextRaw();
	}

	function nextRaw():Int {
		var x = state;
		x ^= x << 13;
		x ^= x >>> 17;
		x ^= x << 5;
		if (x == 0)
			x = 0x2468ACE1;
		state = x;
		return x & 0x7FFFFFFF;
	}

	public function nextInt(bound:Int):Int {
		if (bound <= 1)
			return 0;
		return nextRaw() % bound;
	}

	public function range(minVal:Int, maxVal:Int):Int
		return minVal + nextInt(maxVal - minVal + 1);

	public function nextBool():Bool
		return (nextRaw() & 1) == 1;

	public function pick<T>(items:Array<T>):T
		return items[nextInt(items.length)];

	public function shuffle<T>(items:Array<T>):Array<T> {
		var copy = items.copy();
		var i = copy.length - 1;
		while (i > 0) {
			var j = nextInt(i + 1);
			var tmp = copy[i];
			copy[i] = copy[j];
			copy[j] = tmp;
			i--;
		}
		return copy;
	}
}

class CrossTargetFuzzMain {
	static final WORDS = ["alpha", "beta", "gamma", "delta", "omega", "sigma", "kappa", "zeta"];
	static final UTF8_TOKENS = ["haxe", "café", "naïve", "résumé", "中文", "東京", "中€", "😀", "🚀", "🔥"];
	static final DYADIC_FLOATS = ["-3.5", "-2.25", "-1.5", "-0.5", "0.25", "0.5", "1.25", "2.5", "3.75", "4.5"];

	static function main():Int {
		var args = std.process.Environment.arguments();
		var baseSeed = 20260401;
		var count = 8;
		var outDir:Null<String> = null;
		var singleFile:Null<String> = null;

		var i = 0;
		while (i < args.length) {
			var arg = args[i];
			if (arg == "--seed" && i + 1 < args.length) {
				baseSeed = parseIntArg(args[i + 1], baseSeed);
				i += 2;
			} else if (arg == "--count" && i + 1 < args.length) {
				count = parseIntArg(args[i + 1], count);
				i += 2;
			} else if (arg == "--out-dir" && i + 1 < args.length) {
				outDir = args[i + 1];
				i += 2;
			} else if (arg == "--single" && i + 1 < args.length) {
				singleFile = args[i + 1];
				i += 2;
			} else {
				println('Unknown argument: $arg');
				return 2;
			}
		}

		if (singleFile != null) {
			var program = generateProgram(baseSeed, 0);
			Files.writeText(singleFile, program).unwrap();
			return 0;
		}

		if (outDir == null || outDir.isEmpty()) {
			println("Usage: CrossTargetFuzzMain --seed <N> --count <K> --out-dir <DIR>");
			return 2;
		}

		Files.createDirectory(outDir).unwrap();
		var manifest = new StringBuilder();
		for (caseIndex in 0...count) {
			var caseSeed = deriveSeed(baseSeed, caseIndex);
			var caseName = 'fuzz_s${caseSeed}_c${caseIndex}';
			var source = generateProgram(caseSeed, caseIndex);
			Files.writeText('$outDir/$caseName.hx', source).unwrap();
			manifest.append('$caseName\t$caseSeed\t$caseIndex\n');
		}
		Files.writeText('$outDir/cases.tsv', manifest.toString()).unwrap();
		return 0;
	}

	static function deriveSeed(baseSeed:Int, index:Int):Int {
		var s = (baseSeed + index * 1009) & 0x7FFFFFFF;
		return s == 0 ? index + 17 : s;
	}

	static function parseIntArg(text:String, fallback:Int):Int
		return text.view().parseInt(fallback);

	static function generateProgram(seed:Int, caseIndex:Int):String {
		var rng = new Rng(seed);
		var sb = new StringBuilder();

		sb.append('// Generated by CrossTargetFuzzMain (seed=$seed, case=$caseIndex)\n');
		sb.append('import std.Comparison;\n');
		sb.append('import std.Exception;\n');
		sb.append('import std.Int64;\n');
		sb.append('import std.bytes.Bytes;\n');
		sb.append('import std.bytes.BytesBuffer;\n');
		sb.append('import std.text.StringBuilder;\n\n');

		emitTraceAndMath(sb, rng);
		emitStructs(sb, rng);
		emitEnums(sb, rng);
		emitClassesAndInterfaces(sb, rng);
		emitClosuresAndGenerics(sb, rng);
		emitControlFlowAndTailRec(sb, rng);
		emitDeepUnwindHelpers(sb, rng);
		emitNoGcHelpers(sb, rng);
		emitSections(sb, rng, seed, caseIndex);

		return sb.toString();
	}

	static function emitTraceAndMath(sb:StringBuilder, rng:Rng):Void {
		var initHash = rng.range(17, 997);
		sb.append('class Trace {\n');
		sb.append('\tpublic static var hash:Int = $initHash;\n');
		sb.append('\tpublic static var events:Int = 0;\n\n');
		sb.append('\tpublic static function mix(v:Int):Int {\n');
		sb.append('\t\tvar masked = v & 0x7FFFFFFF;\n');
		sb.append('\t\t// Overflow-free 31-bit rolling hash.\n');
		sb.append('\t\tvar lo = (hash & 0xFFFFF) * 33;\n');
		sb.append('\t\tvar hi = ((hash >>> 20) & 0x7FF) * 19;\n');
		sb.append('\t\thash = ((lo + hi) ^ masked) & 0x7FFFFFFF;\n');
		sb.append('\t\tevents++;\n');
		sb.append('\t\treturn hash;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic static function step(tag:String, v:Int):Int {\n');
		sb.append('\t\tvar h = mix(v);\n');
		sb.append('\t\tprintln(\'$$tag=$$v h=$$h\');\n');
		sb.append('\t\treturn h;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic static function normFloat(f:Float):Int {\n');
		sb.append('\t\tvar clean = f == 0.0 ? 0.0 : f;\n');
		sb.append('\t\treturn Math.trunc(clean * 16.0);\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('function randExprA(a:Int, b:Int, c:Int):Int {\n');
		sb.append('\tvar x = (a & 255) - 64;\n');
		sb.append('\tvar y = (b & 255) - 64;\n');
		sb.append('\tvar z = (c & 127) + 1;\n');
		sb.append('\treturn ' + genIntExpr(rng, ["x", "y", "z"], 3) + ';\n');
		sb.append('}\n\n');

		sb.append('function randExprB(a:Int, b:Int, flag:Bool):Int {\n');
		sb.append('\tvar u = (a & 127) - 32;\n');
		sb.append('\tvar v = (b & 127) - 32;\n');
		sb.append('\tvar picked = flag ? (${genIntExpr(rng, ["u", "v"], 2)}) : (${genIntExpr(rng, ["v", "u"], 2)});\n');
		sb.append('\treturn picked & 0xFFFF;\n');
		sb.append('}\n\n');

		sb.append('function randFloatExpr(a:Float, b:Float):Float {\n');
		sb.append('\tvar r = ' + genFloatExpr(rng, ["a", "b"], 2) + ';\n');
		sb.append('\treturn r == 0.0 ? 0.0 : r;\n');
		sb.append('}\n\n');
	}

	static function genIntExpr(rng:Rng, vars:Array<String>, depth:Int):String {
		if (depth <= 0) {
			if (rng.nextInt(3) == 0)
				return '${rng.range(-15, 29)}';
			return rng.pick(vars);
		}
		var lhs = genIntExpr(rng, vars, depth - 1);
		var rhs = genIntExpr(rng, vars, depth - 1);
		return switch rng.nextInt(8) {
			case 0: '(($lhs) + ($rhs))';
			case 1: '(($lhs) - ($rhs))';
			case 2: '((($lhs) & 63) * ((($rhs) & 31) - 16))';
			case 3: '(($lhs) ^ ($rhs))';
			case 4: '((($lhs) & 255) | (($rhs) & 127))';
			case 5: '((($lhs) & 1023) >> ${rng.range(1, 3)})';
			case 6: '((($lhs) & 511) % ${rng.range(3, 13)})';
			default: '((($lhs) > ($rhs)) ? (($lhs) - ($rhs)) : (($rhs) + ${rng.range(1, 9)}))';
		};
	}

	static function genFloatExpr(rng:Rng, vars:Array<String>, depth:Int):String {
		if (depth <= 0) {
			if (rng.nextInt(3) == 0)
				return rng.pick(DYADIC_FLOATS);
			return rng.pick(vars);
		}
		var lhs = genFloatExpr(rng, vars, depth - 1);
		var rhs = genFloatExpr(rng, vars, depth - 1);
		return switch rng.nextInt(4) {
			case 0: '(($lhs) + ($rhs))';
			case 1: '(($lhs) - ($rhs))';
			case 2: '(($lhs) * 0.5 + ($rhs) * 0.25)';
			default: '((($lhs) >= ($rhs)) ? ($lhs) : ($rhs))';
		};
	}

	static function emitStructs(sb:StringBuilder, rng:Rng):Void {
		var shiftX = rng.range(1, 7);
		var shiftY = rng.range(1, 7);
		sb.append('interface Computable {\n');
		sb.append('\tfunction compute(input:Int):Int;\n');
		sb.append('\tfunction tag():String;\n');
		sb.append('}\n\n');

		sb.append('struct Vec2 implements Equatable {\n');
		sb.append('\tpublic var x:Int;\n');
		sb.append('\tpublic var y:Int;\n\n');
		sb.append('\t@:noGc public function new(x:Int, y:Int) {\n');
		sb.append('\t\tthis.x = x;\n');
		sb.append('\t\tthis.y = y;\n');
		sb.append('\t}\n\n');
		sb.append('\t@:noGc public function shifted(dx:Int, dy:Int):Vec2\n');
		sb.append('\t\treturn new Vec2(x + dx + $shiftX, y + dy - $shiftY);\n\n');
		sb.append('\t@:noGc public function score():Int\n');
		sb.append('\t\treturn (x * 7 + y * 13) & 0xFFFF;\n');
		sb.append('}\n\n');

		sb.append('struct Frame implements Equatable {\n');
		sb.append('\tpublic var origin:Vec2;\n');
		sb.append('\tpublic var aux:Null<Vec2>;\n');
		sb.append('\tpublic var scale:Float;\n');
		sb.append('\tpublic var active:Bool;\n');
		sb.append('\tpublic var label:String;\n\n');
		sb.append('\tpublic function new(origin:Vec2, aux:Null<Vec2>, scale:Float, active:Bool, label:String) {\n');
		sb.append('\t\tthis.origin = origin;\n');
		sb.append('\t\tthis.aux = aux;\n');
		sb.append('\t\tthis.scale = scale;\n');
		sb.append('\t\tthis.active = active;\n');
		sb.append('\t\tthis.label = label;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic function digest():Int {\n');
		sb.append('\t\tvar base = origin.score() + Trace.normFloat(scale) + (active ? 19 : 5) + label.byteLength();\n');
		sb.append('\t\tvar extra = aux == null ? 0 : aux.score();\n');
		sb.append('\t\treturn (base + extra) & 0x7FFFFFFF;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('struct StructWorker implements Computable {\n');
		sb.append('\tpublic var factor:Int;\n');
		sb.append('\tpublic var bias:Int;\n\n');
		sb.append('\tpublic function new(factor:Int, bias:Int) {\n');
		sb.append('\t\tthis.factor = factor;\n');
		sb.append('\t\tthis.bias = bias;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic function compute(input:Int):Int\n');
		sb.append('\t\treturn ((input & 255) * factor + bias) & 0xFFFF;\n\n');
		sb.append('\tpublic function tag():String\n');
		sb.append('\t\treturn "struct-worker";\n');
		sb.append('}\n\n');

		sb.append('struct WideSlot implements Equatable {\n');
		sb.append('\tpublic var wide:Int64;\n');
		sb.append('\tpublic var tag:UInt32;\n');
		sb.append('\tpublic var count:Int;\n\n');
		sb.append('\tpublic function new(wide:Int64, tag:UInt32, count:Int) {\n');
		sb.append('\t\tthis.wide = wide;\n');
		sb.append('\t\tthis.tag = tag;\n');
		sb.append('\t\tthis.count = count < 0 ? 0 : count;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic function fold(divisor:Int):Int {\n');
		sb.append('\t\tvar d = divisor <= 0 ? 3 : divisor;\n');
		sb.append('\t\tvar nonNeg = count < 0 ? 0 : count;\n');
		sb.append('\t\tvar q = (nonNeg / d).toInt();\n');
		sb.append('\t\tvar r = nonNeg % d;\n');
		sb.append('\t\tvar ud:UInt32 = cast d;\n');
		sb.append('\t\tvar uRem:Int = cast (tag % ud);\n');
		sb.append('\t\tvar lo = (wide.low ^ wide.high) & 0xFFFF;\n');
		sb.append('\t\treturn (lo + q + r + uRem) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('function mutateVecByValue(v:Vec2, d:Int):Vec2 {\n');
		sb.append('\tv.x += d;\n');
		sb.append('\tv.y -= d;\n');
		sb.append('\treturn v;\n');
		sb.append('}\n\n');

		sb.append('function mutateFrameByValue(f:Frame, delta:Int):Frame {\n');
		sb.append('\tf.origin.x += delta;\n');
		sb.append('\tf.active = !f.active;\n');
		sb.append('\treturn f;\n');
		sb.append('}\n\n');
	}

	static function emitEnums(sb:StringBuilder, rng:Rng):Void {
		var mixWeight = rng.range(2, 5);
		sb.append('enum ExprNode {\n');
		sb.append('\tZero;\n');
		sb.append('\tLit(v:Int);\n');
		sb.append('\tPt(p:Vec2);\n');
		sb.append('\tAdd(l:ExprNode, r:ExprNode);\n');
		sb.append('\tMix(k:Int, inner:ExprNode);\n');
		sb.append('}\n\n');

		sb.append('enum Choice<T> {\n');
		sb.append('\tEmpty;\n');
		sb.append('\tSingle(v:T);\n');
		sb.append('\tBoth(a:T, b:T);\n');
		sb.append('}\n\n');

		sb.append('function evalNode(node:ExprNode, depth:Int):Int {\n');
		sb.append('\tif (depth <= 0)\n');
		sb.append('\t\treturn 1;\n');
		sb.append('\treturn switch node {\n');
		sb.append('\t\tcase Zero: 0;\n');
		sb.append('\t\tcase Lit(v) if (v < 0): (-v) + 3;\n');
		sb.append('\t\tcase Lit(v): v;\n');
		sb.append('\t\tcase Pt(p): p.score();\n');
		sb.append('\t\tcase Add(Zero, r): (evalNode(r, depth - 1) + 7) & 0xFFFF;\n');
		sb.append('\t\tcase Add(l, r): (evalNode(l, depth - 1) + evalNode(r, depth - 1)) & 0xFFFF;\n');
		sb.append('\t\tcase Mix(k, Lit(v)) if (k > 3): ((k * $mixWeight) + v + 11) & 0xFFFF;\n');
		sb.append('\t\tcase Mix(k, inner): ((k & 15) * $mixWeight + evalNode(inner, depth - 1)) & 0xFFFF;\n');
		sb.append('\t};\n');
		sb.append('}\n\n');

		sb.append('function evalNullableNode(node:Null<ExprNode>):Int {\n');
		sb.append('\treturn switch node {\n');
		sb.append('\t\tcase null: -19;\n');
		sb.append('\t\tcase Zero: 5;\n');
		sb.append('\t\tcase Lit(v): v * 2;\n');
		sb.append('\t\tcase Pt(p): p.x + p.y;\n');
		sb.append('\t\tcase Add(l, r): evalNode(Add(l, r), 6);\n');
		sb.append('\t\tcase Mix(k, inner): evalNode(Mix(k, inner), 6);\n');
		sb.append('\t};\n');
		sb.append('}\n\n');

		sb.append('function evalChoice<T>(choice:Choice<T>, toInt:T->Int, fallback:Int):Int {\n');
		sb.append('\treturn switch choice {\n');
		sb.append('\t\tcase Empty: fallback;\n');
		sb.append('\t\tcase Single(v): toInt(v);\n');
		sb.append('\t\tcase Both(a, b): (toInt(a) + toInt(b) * 3) & 0xFFFF;\n');
		sb.append('\t};\n');
		sb.append('}\n\n');
	}

	static function emitClassesAndInterfaces(sb:StringBuilder, rng:Rng):Void {
		var superBonus = rng.range(3, 19);
		var grandBonus = rng.range(5, 29);

		sb.append('class FuzzError extends Exception {\n');
		sb.append('\tpublic final code:Int;\n\n');
		sb.append('\tpublic function new(msg:String, code:Int) {\n');
		sb.append('\t\tsuper(msg);\n');
		sb.append('\t\tthis.code = code;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('class FuzzDetailError extends FuzzError {\n');
		sb.append('\tpublic final detail:Int;\n\n');
		sb.append('\tpublic function new(msg:String, code:Int, detail:Int) {\n');
		sb.append('\t\tsuper(msg, code);\n');
		sb.append('\t\tthis.detail = detail;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('class BaseWorker implements Computable {\n');
		sb.append('\tpublic var base:Int;\n\n');
		sb.append('\tpublic function new(base:Int)\n');
		sb.append('\t\tthis.base = base;\n\n');
		sb.append('\tpublic function compute(input:Int):Int\n');
		sb.append('\t\treturn ((input & 255) + base) & 0xFFFF;\n\n');
		sb.append('\tpublic function tag():String\n');
		sb.append('\t\treturn "base";\n');
		sb.append('}\n\n');

		sb.append('class MulWorker extends BaseWorker {\n');
		sb.append('\tpublic final mult:Int;\n\n');
		sb.append('\tpublic function new(base:Int, mult:Int) {\n');
		sb.append('\t\tsuper(base);\n');
		sb.append('\t\tthis.mult = mult;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic override function compute(input:Int):Int\n');
		sb.append('\t\treturn (super.compute(input) * mult + $superBonus) & 0xFFFF;\n\n');
		sb.append('\tpublic override function tag():String\n');
		sb.append('\t\treturn "mul";\n');
		sb.append('}\n\n');

		sb.append('class GrandWorker extends MulWorker {\n');
		sb.append('\tpublic final extra:Int;\n\n');
		sb.append('\tpublic function new(base:Int, mult:Int, extra:Int) {\n');
		sb.append('\t\tsuper(base, mult);\n');
		sb.append('\t\tthis.extra = extra;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic override function compute(input:Int):Int\n');
		sb.append('\t\treturn (super.compute(input) + extra + $grandBonus) & 0xFFFF;\n\n');
		sb.append('\tpublic override function tag():String\n');
		sb.append('\t\treturn "grand";\n');
		sb.append('}\n\n');

		sb.append('class BiasWorker extends BaseWorker {\n');
		sb.append('\tpublic final offset:Int;\n\n');
		sb.append('\tpublic function new(base:Int, offset:Int) {\n');
		sb.append('\t\tsuper(base);\n');
		sb.append('\t\tthis.offset = offset;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic override function compute(input:Int):Int\n');
		sb.append('\t\treturn ((input & 255) ^ base) + offset;\n\n');
		sb.append('\tpublic override function tag():String\n');
		sb.append('\t\treturn "bias";\n');
		sb.append('}\n\n');

		sb.append('class Bucket<T> {\n');
		sb.append('\tpublic var item:T;\n');
		sb.append('\tpublic var backup:Null<T>;\n\n');
		sb.append('\tpublic function new(item:T, backup:Null<T> = null) {\n');
		sb.append('\t\tthis.item = item;\n');
		sb.append('\t\tthis.backup = backup;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic function mapTo<R>(fn:T->R):R\n');
		sb.append('\t\treturn fn(item);\n');
		sb.append('}\n\n');

		sb.append('function sumComputables<T:Computable>(items:Array<T>, seedVal:Int):Int {\n');
		sb.append('\tvar total = 0;\n');
		sb.append('\tfor (idx in 0...items.length)\n');
		sb.append('\t\ttotal = (total + items[idx].compute(seedVal + idx) + items[idx].tag().byteLength()) & 0x7FFFFFFF;\n');
		sb.append('\treturn total;\n');
		sb.append('}\n\n');
	}

	static function emitClosuresAndGenerics(sb:StringBuilder, rng:Rng):Void {
		var defScale = rng.range(2, 7);
		var defBonus = rng.range(5, 23);

		sb.append('class CallbackHolder {\n');
		sb.append('\tpublic var fn:Null<Int->Int>;\n');
		sb.append('\tpublic var vecFn:Null<Vec2->Null<Int>>;\n\n');
		sb.append('\tpublic function new(@:escaping fn:Null<Int->Int>, @:escaping vecFn:Null<Vec2->Null<Int>>) {\n');
		sb.append('\t\tthis.fn = fn;\n');
		sb.append('\t\tthis.vecFn = vecFn;\n');
		sb.append('\t}\n\n');
		sb.append('\tpublic function invoke(x:Int, v:Vec2):Int {\n');
		sb.append('\t\tvar a = fn != null ? fn(x) : x + 1;\n');
		sb.append('\t\tvar b = vecFn != null ? (vecFn(v) ?? -7) : v.x;\n');
		sb.append('\t\treturn (a + b) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');

		sb.append('function identityGen<T>(value:T):T\n');
		sb.append('\treturn value;\n\n');

		sb.append('function applyGen<T, R>(value:T, fn:T->R):R\n');
		sb.append('\treturn fn(value);\n\n');

		sb.append('function optCalc(base:Int, ?opt:Null<Int>, scale:Int = $defScale, ?flag:Null<Bool>, ?f:Null<Float>):Int {\n');
		sb.append('\tvar o = opt ?? $defBonus;\n');
		sb.append('\tvar fl = flag ?? false;\n');
		sb.append('\tvar fv = Trace.normFloat(f ?? 1.25);\n');
		sb.append('\tvar res = ((base & 255) + o) * scale + fv;\n');
		sb.append('\treturn fl ? (res ^ 0x55) : res;\n');
		sb.append('}\n\n');

		sb.append('function forwardOpt(base:Int, ?opt:Null<Int>, ?flag:Null<Bool>):Int\n');
		sb.append('\treturn optCalc(base, opt, $defScale + 1, flag);\n\n');

		sb.append('function makeNestedCounter(start:Int):Int->(Int->Int) {\n');
		sb.append('\tvar outerAcc = start;\n');
		sb.append('\tvar outerNull:Null<Int> = (start & 1) == 0 ? null : start;\n');
		sb.append('\tvar outerVec = new Vec2(start & 15, 3);\n');
		sb.append('\treturn (step:Int) -> {\n');
		sb.append('\t\tvar innerAcc = step * 3;\n');
		sb.append('\t\treturn (delta:Int) -> {\n');
		sb.append('\t\t\touterAcc = (outerAcc + delta + 1) & 0xFFFF;\n');
		sb.append('\t\t\touterNull = (outerNull ?? 5) + delta;\n');
		sb.append('\t\t\touterVec = outerVec.shifted(delta & 3, 1);\n');
		sb.append('\t\t\tinnerAcc = (innerAcc + outerAcc + (outerNull ?? 0) + outerVec.score()) & 0xFFFF;\n');
		sb.append('\t\t\treturn innerAcc;\n');
		sb.append('\t\t};\n');
		sb.append('\t};\n');
		sb.append('}\n\n');
	}

	static function emitControlFlowAndTailRec(sb:StringBuilder, rng:Rng):Void {
		var modDiv = rng.range(3, 9);
		var stepAdd = rng.range(2, 11);

		// Pure tail-recursive function (eligible for IrTailRecursion).
		sb.append('function tailPure(n:Int, acc:Int, salt:Int):Int {\n');
		sb.append('\tif (n <= 0)\n');
		sb.append('\t\treturn acc;\n');
		sb.append('\tvar nextAcc = ((acc & 0xFFFF) * 3 + (n ^ salt) + $stepAdd) & 0x7FFFFFFF;\n');
		sb.append('\treturn tailPure(n - 1, nextAcc, (salt + 5) & 63);\n');
		sb.append('}\n\n');

		// Tail-recursive function carrying a value struct accumulator.
		sb.append('function tailStruct(n:Int, acc:Vec2):Vec2 {\n');
		sb.append('\tif (n <= 0)\n');
		sb.append('\t\treturn acc;\n');
		sb.append('\treturn tailStruct(n - 1, new Vec2((acc.x + n) & 1023, (acc.y ^ (n * 3)) & 1023));\n');
		sb.append('}\n\n');

		// Tail-recursive function that conditionally throws (must NOT mis-optimize unwind).
		sb.append('function tailThrow(n:Int, acc:Int, tripAt:Int):Int {\n');
		sb.append('\tif (n <= 0)\n');
		sb.append('\t\treturn acc;\n');
		sb.append('\tif (n == tripAt)\n');
		sb.append('\t\tthrow new FuzzDetailError("tail-trip", acc & 255, n);\n');
		sb.append('\treturn tailThrow(n - 1, (acc + n * $modDiv) & 0xFFFF, tripAt);\n');
		sb.append('}\n\n');

		// Rethrow + defer cleanup + local mutation before throw helper.
		sb.append('function deferAndRethrow(kind:Int, log:Array<Int>):Int {\n');
		sb.append('\tvar mutated = 10;\n');
		sb.append('\tdefer log.push(100 + kind + mutated);\n');
		sb.append('\ttry {\n');
		sb.append('\t\tdefer log.push(200 + kind);\n');
		sb.append('\t\tmutated += kind * 7;\n');
		sb.append('\t\tif (kind == 1)\n');
		sb.append('\t\t\tthrow new FuzzDetailError("detail", mutated, 77);\n');
		sb.append('\t\tif (kind == 2)\n');
		sb.append('\t\t\tthrow new FuzzError("base-err", mutated + 5);\n');
		sb.append('\t\tif (kind == 3)\n');
		sb.append('\t\t\treturn 333 + mutated;\n');
		sb.append('\t\tlog.push(300 + kind);\n');
		sb.append('\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\tlog.push(400 + e.detail + mutated);\n');
		sb.append('\t\tthrow e;\n');
		sb.append('\t} catch (e:FuzzError) {\n');
		sb.append('\t\tlog.push(500 + e.code + mutated);\n');
		sb.append('\t\treturn e.code + mutated;\n');
		sb.append('\t}\n');
		sb.append('\treturn 42 + kind + mutated;\n');
		sb.append('}\n\n');
	}

	static function emitDeepUnwindHelpers(sb:StringBuilder, rng:Rng):Void {
		var leafBias = rng.range(3, 19);
		var midBias = rng.range(5, 23);

		sb.append('function unwindLeaf(mode:Int, depth:Int, log:Array<Int>):Int {\n');
		sb.append('\tvar tag = mode * 10 + depth;\n');
		sb.append('\tdefer log.push(1000 + tag);\n');
		sb.append('\tdefer log.push(1100 + tag);\n');
		sb.append('\ttry {\n');
		sb.append('\t\tdefer log.push(1200 + tag);\n');
		sb.append('\t\tif (mode == 1)\n');
		sb.append('\t\t\treturn $leafBias + depth;\n');
		sb.append('\t\tif (mode == 2)\n');
		sb.append('\t\t\tthrow new FuzzDetailError("leaf-detail", 20 + depth, tag);\n');
		sb.append('\t\tif (mode == 3)\n');
		sb.append('\t\t\tthrow new FuzzError("leaf-base", 30 + depth);\n');
		sb.append('\t\tlog.push(1250 + tag);\n');
		sb.append('\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\tlog.push(1300 + e.code + e.detail);\n');
		sb.append('\t\tthrow e;\n');
		sb.append('\t}\n');
		sb.append('\treturn $leafBias + mode + depth;\n');
		sb.append('}\n\n');

		sb.append('function unwindMid(mode:Int, log:Array<Int>):Int {\n');
		sb.append('\tvar localAcc = $midBias;\n');
		sb.append('\tdefer log.push(2000 + localAcc);\n');
		sb.append('\ttry {\n');
		sb.append('\t\tdefer log.push(2050 + mode);\n');
		sb.append('\t\ttry {\n');
		sb.append('\t\t\tdefer log.push(2100 + localAcc);\n');
		sb.append('\t\t\tlocalAcc += 7;\n');
		sb.append('\t\t\tvar r = unwindLeaf(mode, 1, log);\n');
		sb.append('\t\t\tlocalAcc += r;\n');
		sb.append('\t\t\tif (mode == 4)\n');
		sb.append('\t\t\t\tthrow new FuzzError("mid-err", localAcc);\n');
		sb.append('\t\t\tif (mode == 5)\n');
		sb.append('\t\t\t\treturn localAcc + 11;\n');
		sb.append('\t\t\tlog.push(2150 + mode);\n');
		sb.append('\t\t} catch (e:FuzzError) {\n');
		sb.append('\t\t\tlog.push(2200 + e.code + localAcc);\n');
		sb.append('\t\t\tlocalAcc += 3;\n');
		sb.append('\t\t\tif (mode == 2)\n');
		sb.append('\t\t\t\tthrow e;\n');
		sb.append('\t\t\tif (mode == 3)\n');
		sb.append('\t\t\t\tthrow new FuzzDetailError("mid-wrap", e.code + 1, localAcc);\n');
		sb.append('\t\t\treturn e.code + localAcc;\n');
		sb.append('\t\t}\n');
		sb.append('\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\tlog.push(2300 + e.code + e.detail);\n');
		sb.append('\t\tthrow e;\n');
		sb.append('\t}\n');
		sb.append('\treturn localAcc;\n');
		sb.append('}\n\n');

		sb.append('function unwindTop(mode:Int, log:Array<Int>):Int {\n');
		sb.append('\tdefer log.push(3000 + mode);\n');
		sb.append('\ttry {\n');
		sb.append('\t\tdefer log.push(3100 + mode);\n');
		sb.append('\t\treturn unwindMid(mode, log);\n');
		sb.append('\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\tlog.push(3200 + e.code + e.detail);\n');
		sb.append('\t\treturn e.code * 3 + e.detail;\n');
		sb.append('\t} catch (e:FuzzError) {\n');
		sb.append('\t\tlog.push(3300 + e.code);\n');
		sb.append('\t\treturn e.code * 5;\n');
		sb.append('\t} catch (e:Exception) {\n');
		sb.append('\t\tlog.push(3400 + e.message.byteLength());\n');
		sb.append('\t\treturn 999;\n');
		sb.append('\t}\n');
		sb.append('}\n\n');
	}

	static function emitNoGcHelpers(sb:StringBuilder, rng:Rng):Void {
		var biasDef = rng.range(3, 17);
		sb.append('@:noGc function nogcFoldInts(items:Array<Int>, bias:Null<Int>):Int {\n');
		sb.append('\tvar b = bias ?? $biasDef;\n');
		sb.append('\tvar total = b;\n');
		sb.append('\tvar guard = 0;\n');
		sb.append('\tvar idx = 0;\n');
		sb.append('\twhile (idx < items.length && guard < 32) {\n');
		sb.append('\t\tguard++;\n');
		sb.append('\t\tvar v = items[idx];\n');
		sb.append('\t\tif ((v & 1) == 0)\n');
		sb.append('\t\t\ttotal = (total + (v & 255)) & 0xFFFF;\n');
		sb.append('\t\telse\n');
		sb.append('\t\t\ttotal = (total ^ ((v & 127) + idx)) & 0xFFFF;\n');
		sb.append('\t\tidx++;\n');
		sb.append('\t}\n');
		sb.append('\treturn total;\n');
		sb.append('}\n\n');

		sb.append('@:noGc function nogcStepStructs(items:Array<Vec2>, dx:Int, dy:Int):Vec2 {\n');
		sb.append('\tvar acc = new Vec2(dx, dy);\n');
		sb.append('\tfor (i in 0...items.length) {\n');
		sb.append('\t\tvar moved = items[i].shifted(dx & 7, dy & 7);\n');
		sb.append('\t\titems[i] = moved;\n');
		sb.append('\t\tacc = new Vec2((acc.x + moved.x) & 1023, (acc.y + moved.y) & 1023);\n');
		sb.append('\t}\n');
		sb.append('\treturn acc;\n');
		sb.append('}\n\n');
	}

	static function emitSections(sb:StringBuilder, rng:Rng, seed:Int, caseIndex:Int):Void {
		emitSectionStructs(sb, rng);
		emitSectionNullables(sb, rng);
		emitSectionClosures(sb, rng);
		emitSectionControlFlow(sb, rng);
		emitSectionEnums(sb, rng);
		emitSectionArrays(sb, rng);
		emitSectionDispatchAndNoGc(sb, rng);
		emitSectionInt64AndUnsigned(sb, rng);
		emitSectionUtf8AndBytes(sb, rng);
		emitSectionMaps(sb, rng);
		emitSectionDeepUnwind(sb, rng);

		var sectionNames = rng.shuffle([
			"secStructs",
			"secNullables",
			"secClosures",
			"secControlFlow",
			"secEnums",
			"secArrays",
			"secDispatchAndNoGc",
			"secInt64AndUnsigned",
			"secUtf8AndBytes",
			"secMaps",
			"secDeepUnwind"
		]);
		var loopInit = rng.range(4, 11);
		var seedSalt = seed & 0x7FFF;
		var fArg1 = rng.pick(DYADIC_FLOATS);
		var fArg2 = rng.pick(DYADIC_FLOATS);

		sb.append('function main():Int {\n');
		sb.append('\t// Runtime-initialized seed state so release passes still execute real loops and calls.\n');
		sb.append('\tvar seedBuf = [for (i in 0...$loopInit) ((i * 17 + $seedSalt) ^ (i << 2)) & 0xFFF];\n');
		sb.append('\tvar state = 0;\n');
		sb.append('\tfor (v in seedBuf)\n');
		sb.append('\t\tstate = (state + v) & 0xFFFF;\n');
		sb.append('\tTrace.step("init", state);\n');
		for (name in sectionNames) {
			sb.append('\tstate = $name(state);\n');
		}
		sb.append('\tvar exprRes = randExprA(state, seedBuf[0], seedBuf[seedBuf.length - 1]) + randExprB(state, $caseIndex, (state & 1) == 0) + Trace.normFloat(randFloatExpr($fArg1, $fArg2));\n');
		sb.append('\tvar finalHash = Trace.step("expr", exprRes);\n');
		sb.append('\tprintln(\'final:$$finalHash events:$${Trace.events}\');\n');
		sb.append('\treturn (finalHash % 50) + 10;\n');
		sb.append('}\n');
	}

	static function emitSectionStructs(sb:StringBuilder, rng:Rng):Void {
		var x1 = rng.range(-20, 40);
		var y1 = rng.range(-20, 40);
		var delta = rng.range(2, 13);
		var fLit = rng.pick(DYADIC_FLOATS);
		var w1 = rng.pick(WORDS);
		var w2 = rng.pick(WORDS);
		var arrLen = rng.range(3, 6);

		sb.append('function secStructs(state:Int):Int {\n');
		sb.append('\tvar v0 = new Vec2($x1 + (state & 15), $y1);\n');
		sb.append('\tvar vCopy = v0;\n');
		sb.append('\tvCopy.x += $delta;\n');
		sb.append('\tvar vMut = mutateVecByValue(v0, $delta);\n');
		sb.append('\tvar eq1 = (v0 == new Vec2($x1 + (state & 15), $y1)) ? 1 : 0;\n');
		sb.append('\tvar eq2 = (v0 != vCopy) ? 2 : 0;\n');
		sb.append('\tvar eq3 = (vMut == vCopy && vMut.y != v0.y) ? 4 : 0;\n');
		sb.append('\t// Dynamic round-trip of value struct.\n');
		sb.append('\tvar dynVec:Dynamic = v0;\n');
		sb.append('\tvar unboxedVec:Vec2 = cast dynVec;\n');
		sb.append('\tvar eqDyn = (unboxedVec == v0) ? 256 : 0;\n');
		sb.append('\tvar f0 = new Frame(v0, new Vec2(3, 9), $fLit, true, "$w1");\n');
		sb.append('\tvar f1 = new Frame(v0, new Vec2(3, 9), $fLit, true, "$w1");\n');
		sb.append('\tvar fMut = mutateFrameByValue(f1, $delta);\n');
		sb.append('\tvar fEq = (f0 == f1 ? 8 : 0) + (f0 != fMut ? 16 : 0);\n');
		sb.append('\tvar nv:Null<Vec2> = (state & 1) == 0 ? v0 : null;\n');
		sb.append('\tvar nvEq = (nv == null ? 512 : (nv == v0 ? 1024 : 0));\n');
		sb.append('\tvar fNull = new Frame(vCopy, nv, 1.5, false, "$w2");\n');
		sb.append('\t// Array of nested structs with in-place nested field mutation.\n');
		sb.append('\tvar frames:Array<Frame> = [f0, fNull];\n');
		sb.append('\tframes[0].origin.x += 5;\n');
		sb.append('\tvar frame0 = frames[0];\n');
		sb.append('\tvar frameIso = (f0.origin.x != frame0.origin.x) ? 2048 : 0;\n');
		sb.append('\tvar arr:Array<Vec2> = [for (i in 0...$arrLen) new Vec2(i + $delta, i * 2 - 1)];\n');
		sb.append('\tarr.push(v0);\n');
		sb.append('\tvar popped = arr.pop();\n');
		sb.append('\tvar hasFirst = arr.contains(new Vec2($delta, -1)) ? 32 : 0;\n');
		sb.append('\tvar idxOf = arr.indexOf(new Vec2(1 + $delta, 1));\n');
		sb.append('\tvar removed = arr.remove(new Vec2($delta, -1)) ? 64 : 0;\n');
		sb.append('\tvar optArr:Array<Null<Vec2>> = [null, v0, null, vCopy];\n');
		sb.append('\tvar optIdx = optArr.indexOf(vCopy);\n');
		sb.append('\tvar genCopy = identityGen(f0);\n');
		sb.append('\tgenCopy.origin.y += 99;\n');
		sb.append('\tvar iso = f0.origin.y != genCopy.origin.y ? 128 : 0;\n');
		sb.append('\tvar sum = eq1 + eq2 + eq3 + eqDyn + fEq + nvEq + frameIso + hasFirst + removed + iso + idxOf + optIdx + f0.digest() + frame0.digest() + fNull.digest() + (popped != null ? popped.score() : 0);\n');
		sb.append('\treturn Trace.step("structs", sum & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionNullables(sb:StringBuilder, rng:Rng):Void {
		var k1 = rng.range(1, 30);
		var k2 = rng.range(1, 30);
		var fA = rng.pick(DYADIC_FLOATS);
		var fB = rng.pick(DYADIC_FLOATS);
		var loopCount = rng.range(4, 8);

		sb.append('function secNullables(state:Int):Int {\n');
		sb.append('\tvar ni1:Null<Int> = (state & 1) == 0 ? null : $k1;\n');
		sb.append('\tvar ni2:Null<Int> = (state & 2) == 0 ? $k2 : null;\n');
		sb.append('\tvar nf1:Null<Float> = (state & 4) == 0 ? null : $fA;\n');
		sb.append('\tvar nf2:Null<Float> = $fB;\n');
		sb.append('\tvar nb1:Null<Bool> = (state & 8) == 0 ? null : true;\n');
		sb.append('\tvar nb2:Null<Bool> = (state & 16) == 0 ? false : null;\n');
		sb.append('\tvar cInt = ni1 ?? ni2 ?? ($k1 + $k2);\n');
		sb.append('\tvar cFloat = nf1 ?? nf2 ?? 0.5;\n');
		sb.append('\tvar cBool = nb1 ?? nb2 ?? true;\n');
		sb.append('\t// Loop-carried nullable scalar phis.\n');
		sb.append('\tvar carryInt:Null<Int> = null;\n');
		sb.append('\tvar carryFloat:Null<Float> = null;\n');
		sb.append('\tvar carryBool:Null<Bool> = null;\n');
		sb.append('\tfor (i in 0...$loopCount) {\n');
		sb.append('\t\tif ((i & 1) == 0) {\n');
		sb.append('\t\t\tcarryInt = (carryInt ?? 3) + i + 2;\n');
		sb.append('\t\t\tcarryFloat = (carryFloat ?? 0.25) + 0.5;\n');
		sb.append('\t\t\tcarryBool = !(carryBool ?? false);\n');
		sb.append('\t\t} else if (i == 3) {\n');
		sb.append('\t\t\tcarryInt = null;\n');
		sb.append('\t\t}\n');
		sb.append('\t}\n');
		sb.append('\tvar nullArr:Array<Null<Int>> = [null, $k1, null, $k2];\n');
		sb.append('\tvar arrSum = 0;\n');
		sb.append('\tfor (el in nullArr)\n');
		sb.append('\t\tarrSum += el ?? 7;\n');
		sb.append('\tvar o1 = optCalc(state);\n');
		sb.append('\tvar o2 = optCalc(state, ni1);\n');
		sb.append('\tvar o3 = optCalc(state, $k1, 4, nb1, nf1);\n');
		sb.append('\tvar o4 = forwardOpt(state, ni2, nb2);\n');
		sb.append('\tvar total = (cInt + Trace.normFloat(cFloat) + (cBool ? 11 : 3) + (carryInt ?? -5) + Trace.normFloat(carryFloat ?? 0.0) + (carryBool == true ? 17 : 1) + arrSum + o1 + o2 + o3 + o4) & 0x7FFFFFFF;\n');
		sb.append('\treturn Trace.step("nullables", total);\n');
		sb.append('}\n\n');
	}

	static function emitSectionClosures(sb:StringBuilder, rng:Rng):Void {
		var loops = rng.range(3, 7);
		var startAcc = rng.range(1, 50);

		sb.append('function secClosures(state:Int):Int {\n');
		sb.append('\tvar captured = $startAcc + (state & 31);\n');
		sb.append('\tvar bump = (x:Int) -> {\n');
		sb.append('\t\tcaptured = (captured + x * 3 + 1) & 0xFFFF;\n');
		sb.append('\t\treturn captured;\n');
		sb.append('\t};\n');
		sb.append('\tvar total = 0;\n');
		sb.append('\tfor (i in 0...$loops)\n');
		sb.append('\t\ttotal = (total + applyGen(i + 1, bump)) & 0xFFFF;\n');
		sb.append('\t// Closure mutating captured local right before a throw, observed in catch.\n');
		sb.append('\tvar preThrow = 0;\n');
		sb.append('\ttry {\n');
		sb.append('\t\tpreThrow = bump(9);\n');
		sb.append('\t\tif (preThrow > 0)\n');
		sb.append('\t\t\tthrow new FuzzError("closure-trip", captured);\n');
		sb.append('\t} catch (e:FuzzError) {\n');
		sb.append('\t\ttotal = (total + e.code + captured + preThrow) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tvar maker = makeNestedCounter(captured);\n');
		sb.append('\tvar cA = maker(2);\n');
		sb.append('\tvar cB = maker(5);\n');
		sb.append('\ttotal = (total + cA(3) + cB(4) + cA(1)) & 0xFFFF;\n');
		sb.append('\tvar worker = new MulWorker(7, 3);\n');
		sb.append('\tvar boundFn:Null<Int->Int> = (state & 1) == 0 ? worker.compute : null;\n');
		sb.append('\tvar vecCb:Null<Vec2->Null<Int>> = (state & 2) == 0 ? ((p:Vec2) -> p.x > 0 ? p.score() : null) : null;\n');
		sb.append('\tvar holder = new CallbackHolder(boundFn, vecCb);\n');
		sb.append('\tvar r1 = holder.invoke(state & 63, new Vec2(4, 9));\n');
		sb.append('\tholder.fn = bump;\n');
		sb.append('\tvar r2 = holder.invoke(5, new Vec2(-2, 7));\n');
		sb.append('\treturn Trace.step("closures", (total + r1 + r2 + captured) & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionControlFlow(sb:StringBuilder, rng:Rng):Void {
		var outerBound = rng.range(3, 6);
		var innerBound = rng.range(3, 6);
		var tailN = rng.range(6, 14);
		var tripAt = rng.range(2, tailN - 1);
		var switchWord = rng.pick(WORDS);
		var breakAt = rng.range(2, outerBound);

		sb.append('function secControlFlow(state:Int):Int {\n');
		sb.append('\tvar acc = 0;\n');
		sb.append('\tvar deferTicks = 0;\n');
		sb.append('\tvar gOuter = 0;\n');
		sb.append('\tvar oi = 0;\n');
		sb.append('\twhile (oi < $outerBound && gOuter < 16) {\n');
		sb.append('\t\tgOuter++;\n');
		sb.append('\t\toi++;\n');
		sb.append('\t\tdefer deferTicks += 1;\n');
		sb.append('\t\tvar gInner = 0;\n');
		sb.append('\t\tvar ii = 0;\n');
		sb.append('\t\twhile (ii < $innerBound && gInner < 16) {\n');
		sb.append('\t\t\tgInner++;\n');
		sb.append('\t\t\tii++;\n');
		sb.append('\t\t\ttry {\n');
		sb.append('\t\t\t\tdefer deferTicks += 2;\n');
		sb.append('\t\t\t\tif ((oi + ii) % 3 == 0)\n');
		sb.append('\t\t\t\t\tcontinue;\n');
		sb.append('\t\t\t\tif (oi == $breakAt && ii == 2)\n');
		sb.append('\t\t\t\t\tthrow new FuzzError("loop-throw", oi * 10 + ii);\n');
		sb.append('\t\t\t\tacc += oi * 11 + ii;\n');
		sb.append('\t\t\t} catch (e:FuzzError) {\n');
		sb.append('\t\t\t\tacc += e.code;\n');
		sb.append('\t\t\t\tbreak;\n');
		sb.append('\t\t\t}\n');
		sb.append('\t\t}\n');
		sb.append('\t}\n');
		sb.append('\tvar swInt = switch (state & 7) {\n');
		sb.append('\t\tcase 0, 1: 11;\n');
		sb.append('\t\tcase 2: 29;\n');
		sb.append('\t\tcase 3, 4: 47;\n');
		sb.append('\t\tdefault: 71;\n');
		sb.append('\t};\n');
		sb.append('\tvar keyStr = (state & 1) == 0 ? "$switchWord" : "other";\n');
		sb.append('\tvar swStr = switch keyStr {\n');
		sb.append('\t\tcase "alpha", "beta": 13;\n');
		sb.append('\t\tcase "gamma", "delta": 23;\n');
		sb.append('\t\tcase "omega", "sigma": 37;\n');
		sb.append('\t\tdefault: 53;\n');
		sb.append('\t};\n');
		sb.append('\tvar log:Array<Int> = [];\n');
		sb.append('\tvar caughtSum = 0;\n');
		sb.append('\tfor (k in 0...4) {\n');
		sb.append('\t\ttry {\n');
		sb.append('\t\t\tcaughtSum += deferAndRethrow(k, log);\n');
		sb.append('\t\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\t\tcaughtSum += e.code * 10 + e.detail;\n');
		sb.append('\t\t} catch (e:Exception) {\n');
		sb.append('\t\t\tcaughtSum += e.message.byteLength();\n');
		sb.append('\t\t}\n');
		sb.append('\t}\n');
		sb.append('\tvar logSum = 0;\n');
		sb.append('\tfor (idx in 0...log.length)\n');
		sb.append('\t\tlogSum = (logSum + log[idx] * (idx + 1)) & 0xFFFF;\n');
		sb.append('\tvar tp = tailPure($tailN, state & 255, 7);\n');
		sb.append('\tvar ts = tailStruct($tailN, new Vec2(state & 31, 5)).score();\n');
		sb.append('\tvar tt = 0;\n');
		sb.append('\ttry {\n');
		sb.append('\t\ttt = tailThrow($tailN, 3, $tripAt);\n');
		sb.append('\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\ttt = e.code * 7 + e.detail;\n');
		sb.append('\t}\n');
		sb.append('\tvar ttOk = tailThrow(4, 9, 99);\n');
		sb.append('\treturn Trace.step("ctrl", (acc + deferTicks + swInt + swStr + caughtSum + logSum + tp + ts + tt + ttOk) & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function genExprNode(rng:Rng, depth:Int):String {
		if (depth <= 0) {
			return switch rng.nextInt(3) {
				case 0: 'ExprNode.Zero';
				case 1: 'ExprNode.Lit(${rng.range(-12, 24)})';
				default: 'ExprNode.Pt(new Vec2(${rng.range(-9, 15)}, ${rng.range(-9, 15)}))';
			};
		}
		return switch rng.nextInt(4) {
			case 0: 'ExprNode.Add(${genExprNode(rng, depth - 1)}, ${genExprNode(rng, depth - 1)})';
			case 1: 'ExprNode.Mix(${rng.range(1, 9)}, ${genExprNode(rng, depth - 1)})';
			case 2: 'ExprNode.Pt(new Vec2(${rng.range(-5, 19)}, ${rng.range(-5, 19)}))';
			default: 'ExprNode.Lit(${rng.range(-8, 18)})';
		};
	}

	static function emitSectionEnums(sb:StringBuilder, rng:Rng):Void {
		var tree1 = genExprNode(rng, 2);
		var tree2 = genExprNode(rng, 2);

		sb.append('function secEnums(state:Int):Int {\n');
		sb.append('\tvar e1 = $tree1;\n');
		sb.append('\tvar e2 = $tree2;\n');
		sb.append('\tvar v1 = evalNode(e1, 8);\n');
		sb.append('\tvar v2 = evalNode(e2, 8);\n');
		sb.append('\tvar optNode:Null<ExprNode> = (state & 1) == 0 ? null : e1;\n');
		sb.append('\tvar vNull = evalNullableNode(optNode);\n');
		sb.append('\tvar c1:Choice<Int> = (state & 1) == 0 ? Choice.Single(state & 63) : Choice.Both(7, 13);\n');
		sb.append('\tvar c2:Choice<Vec2> = (state & 2) == 0 ? Choice.Empty : Choice.Both(new Vec2(2, 5), new Vec2(8, 1));\n');
		sb.append('\tvar c3:Choice<Null<Int>> = (state & 4) == 0 ? Choice.Single(null) : Choice.Both(null, 21);\n');
		sb.append('\tvar cv1 = evalChoice(c1, x -> x * 2 + 1, 9);\n');
		sb.append('\tvar cv2 = evalChoice(c2, p -> p.score(), 17);\n');
		sb.append('\tvar cv3 = evalChoice(c3, x -> x ?? 31, 5);\n');
		sb.append('\treturn Trace.step("enums", (v1 + v2 + vNull + cv1 + cv2 + cv3) & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionArrays(sb:StringBuilder, rng:Rng):Void {
		var nInts = rng.range(5, 9);
		var fVals = [for (_ in 0...4) rng.pick(DYADIC_FLOATS)].join(", ");
		var sVals = [for (_ in 0...4) '"${rng.pick(WORDS)}"'].join(", ");
		var mul = rng.range(2, 5);
		var ops = rng.shuffle(["unshift", "insert", "splice", "sort"]);

		sb.append('function secArrays(state:Int):Int {\n');
		sb.append('\tvar ints = [for (i in 0...$nInts) ((i * $mul + (state & 15)) - 4)];\n');
		sb.append('\tvar aliasInts = ints;\n');
		sb.append('\taliasInts.push(19);\n');
		sb.append('\tvar poppedInt = ints.pop() ?? 0;\n');
		for (op in ops) {
			switch op {
				case "unshift":
					sb.append('\taliasInts.unshift(state & 7);\n');
				case "insert":
					sb.append('\tints.insert(1, (state & 31) - 10);\n');
				case "splice":
					sb.append('\tvar sp = ints.splice(1, 1);\n');
					sb.append('\tif (sp.length > 0) ints.push(sp[0]);\n');
				default:
					sb.append('\tints.sort((a, b) -> a - b);\n');
			}
		}
		sb.append('\tvar sliced = ints.slice(1, ints.length - 1);\n');
		sb.append('\tvar mapped = sliced.map(v -> v * 2 + 3);\n');
		sb.append('\tvar filtered = mapped.filter(v -> (v & 1) == 1 && v > 0);\n');
		sb.append('\tfiltered.reverse();\n');
		sb.append('\tvar floats:Array<Float> = [$fVals];\n');
		sb.append('\tfloats.push(0.75);\n');
		sb.append('\tvar fSum = 0;\n');
		sb.append('\tfor (fv in floats)\n');
		sb.append('\t\tfSum += Trace.normFloat(fv);\n');
		sb.append('\tvar strs:Array<String> = [$sVals];\n');
		sb.append('\tvar joined = strs.concat(["tail"]).join("-");\n');
		sb.append('\tvar vecs:Array<Vec2> = [new Vec2(1, 2), new Vec2(3, 4), new Vec2(5, 6)];\n');
		sb.append('\tvar vecMapped = vecs.map(p -> p.shifted(1, 2));\n');
		sb.append('\tvar dynArr:Array<Dynamic> = [state & 31, "hi", new Vec2(2, 3), new BiasWorker(4, 5)];\n');
		sb.append('\tvar dynScore = 0;\n');
		sb.append('\tfor (el in dynArr) {\n');
		sb.append('\t\tif ((el is Int))\n');
		sb.append('\t\t\tdynScore += 1;\n');
		sb.append('\t\telse if ((el is String))\n');
		sb.append('\t\t\tdynScore += 2;\n');
		sb.append('\t\telse if ((el is BaseWorker))\n');
		sb.append('\t\t\tdynScore += 4;\n');
		sb.append('\t\telse\n');
		sb.append('\t\t\tdynScore += 8;\n');
		sb.append('\t}\n');
		sb.append('\tvar oobCaught = 0;\n');
		sb.append('\ttry {\n');
		sb.append('\t\tvar bad = ints[ints.length + 3];\n');
		sb.append('\t\toobCaught = bad;\n');
		sb.append('\t} catch (_:Exception) {\n');
		sb.append('\t\toobCaught = 99;\n');
		sb.append('\t}\n');
		sb.append('\tvar acc = poppedInt + fSum + joined.byteLength() + dynScore + oobCaught + ints.length;\n');
		sb.append('\tfor (v in filtered)\n');
		sb.append('\t\tacc = (acc + v) & 0xFFFF;\n');
		sb.append('\tfor (p in vecMapped)\n');
		sb.append('\t\tacc = (acc + p.score()) & 0xFFFF;\n');
		sb.append('\treturn Trace.step("arrays", acc & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionDispatchAndNoGc(sb:StringBuilder, rng:Rng):Void {
		var bBase = rng.range(3, 19);
		var mMult = rng.range(2, 6);
		var gExtra = rng.range(1, 13);
		var oBias = rng.range(4, 21);
		var sFac = rng.range(2, 5);
		var sBias = rng.range(1, 15);

		sb.append('function secDispatchAndNoGc(state:Int):Int {\n');
		sb.append('\tvar mono = new MulWorker($bBase, $mMult);\n');
		sb.append('\tvar grand = new GrandWorker($bBase + 1, $mMult, $gExtra);\n');
		sb.append('\tvar bias = new BiasWorker($bBase + 2, $oBias);\n');
		sb.append('\tvar base = new BaseWorker($bBase + 5);\n');
		sb.append('\tvar sw = new StructWorker($sFac, $sBias);\n');
		sb.append('\tvar monoRes = mono.compute(state) + grand.compute(state + 1);\n');
		sb.append('\tvar polyBases:Array<BaseWorker> = [base, mono, grand, bias];\n');
		sb.append('\tvar polySum = sumComputables(polyBases, state);\n');
		sb.append('\tvar ifaceArr:Array<Computable> = [base, mono, grand, bias, sw];\n');
		sb.append('\tvar ifaceSum = sumComputables(ifaceArr, state + 3);\n');
		sb.append('\tvar bucket = new Bucket<BaseWorker>(grand, bias);\n');
		sb.append('\tvar bucketVec = new Bucket<Vec2>(new Vec2($bBase, $mMult));\n');
		sb.append('\tvar bucketInt = new Bucket<Int>(state & 63, 7);\n');
		sb.append('\tvar bucketRes = bucket.mapTo(w -> w.compute(state + 7)) + bucketVec.mapTo(v -> v.score()) + bucketInt.mapTo(n -> n * 3);\n');
		sb.append('\t// Runtime type tests (`is`) across classes, multi-level subclasses, interfaces, primitives, arrays, and null.\n');
		sb.append('\tvar dGrand:Dynamic = grand;\n');
		sb.append('\tvar dBias:Dynamic = bias;\n');
		sb.append('\tvar dArr:Dynamic = [1, 2, 3];\n');
		sb.append('\tvar dNull:Dynamic = null;\n');
		sb.append('\tvar dInt:Dynamic = 42;\n');
		sb.append('\tvar dStr:Dynamic = "fuzz";\n');
		sb.append('\tvar typeMask = 0;\n');
		sb.append('\tif ((dGrand is GrandWorker)) typeMask |= 1;\n');
		sb.append('\tif ((dGrand is MulWorker)) typeMask |= 2;\n');
		sb.append('\tif ((dGrand is BaseWorker)) typeMask |= 4;\n');
		sb.append('\tif ((dGrand is Computable)) typeMask |= 8;\n');
		sb.append('\tif (!(dGrand is BiasWorker)) typeMask |= 16;\n');
		sb.append('\tif ((dBias is BiasWorker) && (dBias is BaseWorker) && !(dBias is MulWorker)) typeMask |= 32;\n');
		sb.append('\tif ((dArr is Array)) typeMask |= 64;\n');
		sb.append('\tif (!(dNull is BaseWorker) && !(dNull is Computable)) typeMask |= 128;\n');
		sb.append('\tif ((dInt is Int) && !(dInt is String)) typeMask |= 256;\n');
		sb.append('\tif ((dStr is String) && !(dStr is Int)) typeMask |= 512;\n');
		sb.append('\t// @:noGc helper functions on arrays of primitives and value structs.\n');
		sb.append('\tvar nogcInts = [for (i in 0...8) (i * 5 + (state & 31))];\n');
		sb.append('\tvar ng1 = nogcFoldInts(nogcInts, (state & 1) == 0 ? null : 13);\n');
		sb.append('\tvar nogcVecs = [for (i in 0...5) new Vec2(i + 1, i * 2)];\n');
		sb.append('\tvar ngVec = nogcStepStructs(nogcVecs, state & 7, (state >> 3) & 7);\n');
		sb.append('\tvar total = (monoRes + polySum + ifaceSum + bucketRes + typeMask + ng1 + ngVec.score() + nogcVecs[0].score()) & 0x7FFFFFFF;\n');
		sb.append('\treturn Trace.step("dispatch_nogc", total);\n');
		sb.append('}\n\n');
	}

	static function emitSectionInt64AndUnsigned(sb:StringBuilder, rng:Rng):Void {
		var hiSeed = rng.range(1, 0x0FFF);
		var divK = rng.range(3, 19);
		var uDivK = rng.range(3, 23);
		var shiftA = rng.range(1, 15);
		var shiftB = rng.range(17, 35);
		var loopN = rng.range(6, 12);

		sb.append('function secInt64AndUnsigned(state:Int):Int {\n');
		sb.append('\t// Int64 arithmetic, bitwise, signed/unsigned compare, and boundary values.\n');
		sb.append('\tvar a = Int64.make($hiSeed + (state & 255), ((state * 97) | 1));\n');
		sb.append('\tvar b = Int64.ofInt(-((state & 63) + $divK));\n');
		sb.append('\tvar minusOne = Int64.ofInt(-1);\n');
		sb.append('\tvar zero64 = Int64.ofInt(0);\n');
		sb.append('\tvar one64 = Int64.ofInt(1);\n');
		sb.append('\tvar max32 = Int64.ofInt(0x7FFFFFFF);\n');
		sb.append('\tvar sum64 = (a + b) - (max32 ^ minusOne);\n');
		sb.append('\tvar prod64 = (Int64.ofInt((state & 255) + 13) * Int64.ofInt($divK * 7)) + (-b);\n');
		sb.append('\tvar div64 = Int64.ofInt($divK);\n');
		sb.append('\tvar qPos = a / div64;\n');
		sb.append('\tvar rPos = a % div64;\n');
		sb.append('\tvar qNeg = Int64.div(b * Int64.ofInt(37), div64);\n');
		sb.append('\tvar rNeg = Int64.mod(b * Int64.ofInt(37), div64);\n');
		sb.append('\tvar bitMix = ((sum64 & prod64) | (qPos ^ rPos)) + ((~a) ^ qNeg ^ rNeg);\n');
		sb.append('\tvar iMin:Int = Int.MIN;\n');
		sb.append('\tvar minShift = ((iMin >> 1) ^ (iMin >>> 1)) & 0xFFFF;\n');
		sb.append('\t// Runtime shift counts covering in-range, 32-bit boundary, and out-of-range (>=64, negative).\n');
		sb.append('\tvar shiftCounts = [0, 1, $shiftA, 31, 32, $shiftB, 63, 64, 65, -1];\n');
		sb.append('\tvar shiftAcc = zero64;\n');
		sb.append('\tfor (sc in shiftCounts) {\n');
		sb.append('\t\tvar opSh = (a << sc) ^ (b >> sc) ^ (minusOne >>> sc);\n');
		sb.append('\t\tvar fnSh = Int64.shl(one64, sc) ^ Int64.shr(b, sc) ^ Int64.ushr(minusOne, sc);\n');
		sb.append('\t\tshiftAcc = shiftAcc ^ opSh ^ fnSh;\n');
		sb.append('\t}\n');
		sb.append('\tvar cmpMask = 0;\n');
		sb.append('\tif (Int64.compare(minusOne, one64) < 0) cmpMask |= 1;\n');
		sb.append('\tif (Int64.ucompare(minusOne, one64) > 0) cmpMask |= 2;\n');
		sb.append('\tif (Int64.compare(zero64, max32) < 0) cmpMask |= 4;\n');
		sb.append('\tif (Int64.ucompare(a, zero64) > 0) cmpMask |= 8;\n');
		sb.append('\tvar strLen64 = Int64.toStr(sum64).byteLength();\n');
		sb.append('\t// UInt32 and UInt64 unsigned division, modulo, shifts, comparisons, and wrap edges.\n');
		sb.append('\tvar uTop:UInt32 = UInt32.MAX;\n');
		sb.append('\tvar uHigh:UInt32 = 0x80000000;\n');
		sb.append('\tvar uMaxSigned:UInt32 = 0x7FFFFFFF;\n');
		sb.append('\tvar uZero:UInt32 = UInt32.MIN;\n');
		sb.append('\tvar uOne:UInt32 = 1;\n');
		sb.append('\tvar uFromNeg:UInt32 = cast (-1);\n');
		sb.append('\tvar uDiv:UInt32 = cast ($uDivK + (state & 7));\n');
		sb.append('\tif (uZero < uOne && uOne < uMaxSigned && uMaxSigned < uHigh && uHigh < uTop && uFromNeg == uTop) cmpMask |= 16;\n');
		sb.append('\tif (uTop + uOne == uZero && (uHigh >> 31) == uOne) cmpMask |= 32;\n');
		sb.append('\tvar u32Rem1:Int = cast (uTop % uDiv);\n');
		sb.append('\tvar u32Rem2:Int = cast ((uHigh + (cast (state & 255):UInt32)) % uDiv);\n');
		sb.append('\tvar u32PowRem:Int = cast ((uHigh % (cast 8:UInt32)) + (uTop % (cast 7:UInt32)));\n');
		sb.append('\tvar u32Shift:Int = cast ((uTop >> ($shiftA & 15)) & (cast 0xFFFF:UInt32));\n');
		sb.append('\tvar u64Top:UInt64 = 0xFFFFFFFFFFFFFFFF;\n');
		sb.append('\tvar u64High:UInt64 = 0x8000000000000001;\n');
		sb.append('\tvar u64Div:UInt64 = cast ($uDivK + (state & 15));\n');
		sb.append('\tvar u64Q = u64Top / u64Div;\n');
		sb.append('\tvar u64R = u64Top % u64Div;\n');
		sb.append('\tvar u64Q2 = u64High / u64Div;\n');
		sb.append('\tvar u64R2 = u64High % u64Div;\n');
		sb.append('\tif (u64Top > u64High && u64High > u64Div && (u64Top >> 63) == 1) cmpMask |= 64;\n');
		sb.append('\t// Provably non-negative Int modulo/division loop exercising IrIntFieldRanges UnsignedDiv/UnsignedMod.\n');
		sb.append('\tvar nonNegSum = 0;\n');
		sb.append('\tfor (i in 0...$loopN) {\n');
		sb.append('\t\tvar num = (i * 19 + (state & 255)) & 0x7FFF;\n');
		sb.append('\t\tvar den = (i % 5) + 2;\n');
		sb.append('\t\tvar q = (num / den).toInt();\n');
		sb.append('\t\tvar r = num % den;\n');
		sb.append('\t\tnonNegSum = (nonNegSum + q * 3 + r) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\t// Int64 and UInt32 in value structs and arrays.\n');
		sb.append('\tvar i64Arr:Array<Int64> = [a, b, sum64, bitMix, shiftAcc];\n');
		sb.append('\ti64Arr.push(qPos + rPos);\n');
		sb.append('\tvar popped64 = i64Arr.pop() ?? zero64;\n');
		sb.append('\tvar u32Arr:Array<UInt32> = [uZero, uOne, uMaxSigned, uHigh, uTop];\n');
		sb.append('\tvar slots:Array<WideSlot> = [\n');
		sb.append('\t\tnew WideSlot(a, uHigh, (state & 127) + 10),\n');
		sb.append('\t\tnew WideSlot(sum64, uTop, (state & 63) + 25),\n');
		sb.append('\t\tnew WideSlot(shiftAcc, uMaxSigned, (state & 31) + 40)\n');
		sb.append('\t];\n');
		sb.append('\tvar slotCopy = slots[0];\n');
		sb.append('\tslotCopy.wide = slotCopy.wide + one64;\n');
		sb.append('\tvar slotIso = (slotCopy != slots[0]) ? 128 : 0;\n');
		sb.append('\tvar slotSum = 0;\n');
		sb.append('\tfor (idx in 0...slots.length) {\n');
		sb.append('\t\tvar cur = slots[idx];\n');
		sb.append('\t\tslotSum = (slotSum + cur.fold($divK + idx)) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tvar arrHash = 0;\n');
		sb.append('\tfor (v in i64Arr)\n');
		sb.append('\t\tarrHash = (arrHash ^ ((v.low ^ v.high) & 0xFFFF)) & 0xFFFF;\n');
		sb.append('\tfor (uv in u32Arr) {\n');
		sb.append('\t\tvar ui:Int = cast (uv % uDiv);\n');
		sb.append('\t\tarrHash = (arrHash + ui) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tvar u64Fold:Int = cast ((u64Q ^ u64R ^ u64Q2 ^ u64R2) & (cast 0xFFFF:UInt64));\n');
		sb.append('\tvar total = ((bitMix.low ^ bitMix.high ^ shiftAcc.low ^ popped64.low) & 0xFFFF) + minShift + cmpMask + strLen64 + u32Rem1 + u32Rem2 + u32PowRem + u32Shift + u64Fold + nonNegSum + slotIso + slotSum + arrHash;\n');
		sb.append('\treturn Trace.step("int64_uint", total & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionUtf8AndBytes(sb:StringBuilder, rng:Rng):Void {
		var t1 = rng.pick(UTF8_TOKENS);
		var t2 = rng.pick(UTF8_TOKENS);
		var t3 = rng.pick(UTF8_TOKENS);
		var dblA = rng.pick(DYADIC_FLOATS);
		var dblB = rng.pick(DYADIC_FLOATS);
		var fillSeed = rng.range(1, 120);
		var intVal = rng.range(-500000, 500000);

		sb.append('function secUtf8AndBytes(state:Int):Int {\n');
		sb.append('\t// Multi-byte UTF-8 string operations (ASCII, accented, CJK, emoji).\n');
		sb.append('\tvar sample = "aé中😀|" + "$t1" + "|" + "$t2" + "|" + "$t3" + "|é中😀z";\n');
		sb.append('\tvar sb = new StringBuilder();\n');
		sb.append('\tsb.append("a");\n');
		sb.append('\tsb.appendChar(0xE9);\n');
		sb.append('\tsb.appendChar(0x4E2D);\n');
		sb.append('\tsb.appendChar(0x1F600);\n');
		sb.append('\tsb.append("|");\n');
		sb.append('\tsb.append("$t1|$t2|$t3|");\n');
		sb.append('\tsb.append("é中");\n');
		sb.append('\tsb.append(String.fromCharCode(0x1F600));\n');
		sb.append('\tsb.append("z");\n');
		sb.append('\tvar built = sb.toString();\n');
		sb.append('\tvar eqBuilt = (built == sample && sb.byteLength() == sample.byteLength()) ? 1 : 0;\n');
		sb.append('\tvar bLen = sample.byteLength();\n');
		sb.append('\tvar cpCount = sample.codePointCount();\n');
		sb.append('\tvar u8 = sample.utf8Bytes();\n');
		sb.append('\tvar idxMid = u8.indexOf("中");\n');
		sb.append('\tvar lastEmoji = u8.lastIndexOf("😀");\n');
		sb.append('\tvar subUtf8 = u8.slice(1, 10);\n');
		sb.append('\tvar takeDrop = u8.take(3).byteLength() + u8.drop(bLen - 5).byteLength();\n');
		sb.append('\tvar foundIdx = sample.find("😀");\n');
		sb.append('\tvar lastIdx = sample.findLast("é");\n');
		sb.append('\tvar cpCheck = (foundIdx != null ? sample.codePointAt(foundIdx) : 0) & 0xFFFF;\n');
		sb.append('\tvar sliceLen = (foundIdx != null && lastIdx != null && foundIdx.offset() <= lastIdx.offset()) ? sample.slice(foundIdx, lastIdx).byteLength() : subUtf8.byteLength();\n');
		sb.append('\tvar parts = sample.split("|");\n');
		sb.append('\tvar rejoined = parts.join("::");\n');
		sb.append('\tvar replaced = sample.replace("😀", "★");\n');
		sb.append('\tvar trimmed = ("  \\t" + sample + " \\n").trim();\n');
		sb.append('\tvar cased = ("AbCéÉ中😀").toLowerCase() + ("AbCéÉ中😀").toUpperCase();\n');
		sb.append('\tvar strFlags = eqBuilt + (sample.startsWith("aé") ? 2 : 0) + (sample.endsWith("😀z") ? 4 : 0) + (trimmed == sample ? 8 : 0);\n');
		sb.append('\t// Bytes allocation, typed scalar get/set, sub, blit (including overlapping), view, compare, UTF-8 round-trip.\n');
		sb.append('\tvar raw = Bytes.ofString(sample);\n');
		sb.append('\tvar roundTrip = (raw.length == bLen && raw.toString() == sample && raw.getString(0, raw.length) == sample) ? 16 : 0;\n');
		sb.append('\tvar subStrOk = (idxMid >= 0 && raw.getString(idxMid, "中".byteLength()) == "中") ? 32 : 0;\n');
		sb.append('\tvar buf = Bytes.alloc(32);\n');
		sb.append('\tbuf.fill(0, 32, ($fillSeed + (state & 63)) & 0xFF);\n');
		sb.append('\tbuf.set(0, (state & 0xFF));\n');
		sb.append('\tbuf.set(1, 0xCA);\n');
		sb.append('\tbuf.setUInt16(2, (0x1234 + (state & 255)) & 0xFFFF);\n');
		sb.append('\tbuf.setInt32(4, $intVal + state);\n');
		sb.append('\tbuf.setInt64(8, Int64.make(0x01020304, -55 + (state & 255)));\n');
		sb.append('\tbuf.setDouble(16, $dblA);\n');
		sb.append('\tbuf.setDouble(24, $dblB);\n');
		sb.append('\tvar rB0 = buf.get(0) + buf.get(1);\n');
		sb.append('\tvar rU16 = buf.getUInt16(2);\n');
		sb.append('\tvar rI32 = buf.getInt32(4);\n');
		sb.append('\tvar rI64 = buf.getInt64(8);\n');
		sb.append('\tvar rD1 = Trace.normFloat(buf.getDouble(16));\n');
		sb.append('\tvar rD2 = Trace.normFloat(buf.getDouble(24));\n');
		sb.append('\tvar sliced = buf.sub(4, 20);\n');
		sb.append('\tvar dst = Bytes.alloc(28);\n');
		sb.append('\tdst.blit(2, sliced, 0, 20);\n');
		sb.append('\tvar cmpBefore = sliced.compare(dst.sub(2, 20));\n');
		sb.append('\t// Overlapping self-blit inside dst.\n');
		sb.append('\tdst.blit(5, dst, 2, 16);\n');
		sb.append('\tvar view = Bytes.view(dst, 2, 8);\n');
		sb.append('\tview.set(0, 0x5A);\n');
		sb.append('\tvar viewOk = (dst.get(2) == 0x5A) ? 64 : 0;\n');
		sb.append('\tvar cmpOrd = (Bytes.ofString("a").compare(Bytes.ofString("é")) < 0 ? 128 : 0) + (raw.compare(Bytes.ofString(built)) == 0 ? 256 : 0) + (cmpBefore == 0 ? 512 : 0);\n');
		sb.append('\tvar bb = new BytesBuffer(8);\n');
		sb.append('\tbb.addByte(0x7E);\n');
		sb.append('\tbb.addInt32(rI32);\n');
		sb.append('\tbb.addDouble($dblA);\n');
		sb.append('\tbb.addString(sample);\n');
		sb.append('\tvar bbBytes = bb.getBytes();\n');
		sb.append('\tvar oobBytes = 0;\n');
		sb.append('\ttry {\n');
		sb.append('\t\tvar bad = buf.get(buf.length);\n');
		sb.append('\t\toobBytes = bad;\n');
		sb.append('\t} catch (_:Exception) {\n');
		sb.append('\t\toobBytes = 1024;\n');
		sb.append('\t}\n');
		sb.append('\tvar dstFold = 0;\n');
		sb.append('\tfor (i in 0...dst.length)\n');
		sb.append('\t\tdstFold = (dstFold * 7 + dst.get(i)) & 0xFFFF;\n');
		sb.append('\tvar total = bLen + cpCount + idxMid + lastEmoji + takeDrop + cpCheck + sliceLen + rejoined.byteLength() + replaced.byteLength() + cased.byteLength() + strFlags + roundTrip + subStrOk + rB0 + rU16 + (rI32 & 0xFFFF) + ((rI64.low ^ rI64.high) & 0xFFFF) + rD1 + rD2 + viewOk + cmpOrd + bbBytes.length + bbBytes.toHex().byteLength() + oobBytes + dstFold;\n');
		sb.append('\treturn Trace.step("utf8_bytes", total & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}

	static function emitSectionMaps(sb:StringBuilder, rng:Rng):Void {
		var sKeys = rng.shuffle(["alpha", "beta", "café", "中文", "😀", "omega"]);
		var nOps = rng.range(6, 11);
		var remKey = rng.range(1, 5);

		sb.append('function secMaps(state:Int):Int {\n');
		sb.append('\t// 1. Map<String, Int> with ASCII + UTF-8 keys, overwrites, removes, copy, clear & repopulate.\n');
		sb.append('\tvar sm = new Map<String, Int>();\n');
		for (idx in 0...sKeys.length) {
			var k = sKeys[idx];
			sb.append('\tsm.set("$k", ((state + ${idx * 13 + 7}) & 0xFFF));\n');
		}
		sb.append('\tvar dynUtf8Key = "ca" + "f" + String.fromCharCode(0xE9);\n');
		sb.append('\tvar dynLookup = (sm.exists(dynUtf8Key) ? 1 : 0) + (sm.get(dynUtf8Key) ?? -1);\n');
		sb.append('\tsm.set(dynUtf8Key, (state & 255) + 500);\n');
		sb.append('\tvar remS = sm.remove("${sKeys[0]}") ? 2 : 0;\n');
		sb.append('\tvar remMiss = sm.remove("nonexistent-key") ? 4 : 0;\n');
		sb.append('\tvar smCopy = sm.copy();\n');
		sb.append('\tsm.clear();\n');
		sb.append('\tvar smClearedEmpty = sm.size() == 0 ? 8 : 0;\n');
		sb.append('\tsm.set("repop-1", state & 127);\n');
		sb.append('\tsm.set("🚀", (state & 63) + 99);\n');
		sb.append('\t// Sorted-key deterministic checksums (never depend on hash iteration order).\n');
		sb.append('\tvar copyKeys = smCopy.keyArray();\n');
		sb.append('\tcopyKeys.sort((a, b) -> Comparison.compare(a, b));\n');
		sb.append('\tvar smHash = smCopy.size() * 17;\n');
		sb.append('\tfor (k in copyKeys) {\n');
		sb.append('\t\tvar v = smCopy.get(k) ?? -1;\n');
		sb.append('\t\tsmHash = (smHash * 31 + k.byteLength() * 13 + v) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tvar kvKeys:Array<String> = [];\n');
		sb.append('\tfor (k => _ in sm)\n');
		sb.append('\t\tkvKeys.push(k);\n');
		sb.append('\tkvKeys.sort((a, b) -> Comparison.compare(a, b));\n');
		sb.append('\tfor (k in kvKeys)\n');
		sb.append('\t\tsmHash = (smHash * 19 + k.byteLength() + (sm.get(k) ?? 0)) & 0xFFFF;\n');
		sb.append('\t// 2. Map<Int, Vec2> with mutation, value isolation, remove, clear & repopulate.\n');
		sb.append('\tvar vm = new Map<Int, Vec2>();\n');
		sb.append('\tfor (i in 0...$nOps) {\n');
		sb.append('\t\tvar key = (i * 3 + (state & 3)) % 7;\n');
		sb.append('\t\tvm.set(key, new Vec2(i + (state & 15), i * 2 - 3));\n');
		sb.append('\t}\n');
		sb.append('\tvar gotV = vm.get($remKey);\n');
		sb.append('\tvar vIso = 0;\n');
		sb.append('\tif (gotV != null) {\n');
		sb.append('\t\tvar origX = gotV.x;\n');
		sb.append('\t\tgotV.x += 77;\n');
		sb.append('\t\tvar againV = vm.get($remKey);\n');
		sb.append('\t\tif (againV != null && againV.x == origX) vIso = 16;\n');
		sb.append('\t}\n');
		sb.append('\tvar remV = vm.remove($remKey) ? 32 : 0;\n');
		sb.append('\tvar vKeys = vm.keyArray();\n');
		sb.append('\tvKeys.sort((a, b) -> a - b);\n');
		sb.append('\tvar vmHash = vm.size() * 11;\n');
		sb.append('\tfor (k in vKeys) {\n');
		sb.append('\t\tvar pv = vm.get(k);\n');
		sb.append('\t\tvmHash = (vmHash * 29 + k * 7 + (pv != null ? pv.score() : -1)) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tvm.clear();\n');
		sb.append('\tvm.set(42, new Vec2(state & 31, 9));\n');
		sb.append('\tvar afterClearV = vm.get(42);\n');
		sb.append('\tvmHash = (vmHash + (afterClearV != null ? afterClearV.score() : 0)) & 0xFFFF;\n');
		sb.append('\t// 3. Map<Int, Null<Int>> distinguishing present-null from absent keys.\n');
		sb.append('\tvar nm = new Map<Int, Null<Int>>();\n');
		sb.append('\tfor (i in 0...$nOps) {\n');
		sb.append('\t\tif ((i & 1) == 0)\n');
		sb.append('\t\t\tnm.set(i, null);\n');
		sb.append('\t\telse\n');
		sb.append('\t\t\tnm.set(i, i * 11 + (state & 31));\n');
		sb.append('\t}\n');
		sb.append('\t// Overwrite null -> non-null and non-null -> null, plus remove.\n');
		sb.append('\tnm.set(0, 777);\n');
		sb.append('\tnm.set(1, null);\n');
		sb.append('\tvar nullPresent = (nm.exists(1) && nm.get(1) == null) ? 64 : 0;\n');
		sb.append('\tvar remN = nm.remove(2) ? 128 : 0;\n');
		sb.append('\tvar absentAfterRem = (!nm.exists(2) && nm.get(2) == null) ? 256 : 0;\n');
		sb.append('\tvar nKeys = nm.keyArray();\n');
		sb.append('\tnKeys.sort((a, b) -> a - b);\n');
		sb.append('\tvar nmHash = nm.size() * 23;\n');
		sb.append('\tfor (k in nKeys) {\n');
		sb.append('\t\tvar nv = nm.get(k);\n');
		sb.append('\t\tnmHash = (nmHash * 17 + k * 5 + (nv == null ? -13 : nv)) & 0xFFFF;\n');
		sb.append('\t}\n');
		sb.append('\tnm.clear();\n');
		sb.append('\tnm.set(9, null);\n');
		sb.append('\tnm.set(10, state & 255);\n');
		sb.append('\tvar nmFinal = (nm.exists(9) && nm.get(9) == null ? 512 : 0) + (nm.get(10) ?? 0);\n');
		sb.append('\tvar total = (dynLookup + remS + remMiss + smClearedEmpty + smHash + vIso + remV + vmHash + nullPresent + remN + absentAfterRem + nmHash + nmFinal) & 0x7FFFFFFF;\n');
		sb.append('\treturn Trace.step("maps", total);\n');
		sb.append('}\n\n');
	}

	static function emitSectionDeepUnwind(sb:StringBuilder, rng:Rng):Void {
		var modes = rng.shuffle([0, 1, 2, 3, 4, 5]);
		var modeList = [for (m in modes) '$m'].join(", ");
		var outerN = rng.range(3, 5);
		var innerN = rng.range(3, 5);
		var breakOuter = rng.range(1, outerN - 1);

		sb.append('function secDeepUnwind(state:Int):Int {\n');
		sb.append('\tvar log:Array<Int> = [];\n');
		sb.append('\tvar resAcc = 0;\n');
		sb.append('\t// Multi-frame exception unwinding + early return + LIFO defer trace across unwindTop -> unwindMid -> unwindLeaf.\n');
		sb.append('\tvar modes = [$modeList];\n');
		sb.append('\tfor (m in modes)\n');
		sb.append('\t\tresAcc = (resAcc + unwindTop(m, log)) & 0xFFFF;\n');
		sb.append('\t// 3-level nested try/catch/defer inside nested loops with continue, break, and rethrown exceptions.\n');
		sb.append('\tfor (oi in 0...$outerN) {\n');
		sb.append('\t\tdefer log.push(4000 + oi);\n');
		sb.append('\t\ttry {\n');
		sb.append('\t\t\tdefer log.push(4050 + oi);\n');
		sb.append('\t\t\tfor (ii in 0...$innerN) {\n');
		sb.append('\t\t\t\tdefer log.push(4100 + oi * 10 + ii);\n');
		sb.append('\t\t\t\ttry {\n');
		sb.append('\t\t\t\t\tdefer log.push(4200 + oi * 10 + ii);\n');
		sb.append('\t\t\t\t\ttry {\n');
		sb.append('\t\t\t\t\t\tdefer log.push(4300 + oi * 10 + ii);\n');
		sb.append('\t\t\t\t\t\ttry {\n');
		sb.append('\t\t\t\t\t\t\tdefer log.push(4400 + oi * 10 + ii);\n');
		sb.append('\t\t\t\t\t\t\tif (((oi + ii + (state & 1)) % 3) == 0)\n');
		sb.append('\t\t\t\t\t\t\t\tcontinue;\n');
		sb.append('\t\t\t\t\t\t\tif (oi == $breakOuter && ii == 1)\n');
		sb.append('\t\t\t\t\t\t\t\tthrow new FuzzDetailError("deep-loop", oi * 10 + ii, 88);\n');
		sb.append('\t\t\t\t\t\t\tif (ii == $innerN - 1)\n');
		sb.append('\t\t\t\t\t\t\t\tbreak;\n');
		sb.append('\t\t\t\t\t\t\tlog.push(4500 + oi * 10 + ii);\n');
		sb.append('\t\t\t\t\t\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\t\t\t\t\t\tlog.push(4600 + e.code);\n');
		sb.append('\t\t\t\t\t\t\tthrow e;\n');
		sb.append('\t\t\t\t\t\t}\n');
		sb.append('\t\t\t\t\t} catch (e:FuzzError) {\n');
		sb.append('\t\t\t\t\t\tlog.push(4700 + e.code);\n');
		sb.append('\t\t\t\t\t\tthrow e;\n');
		sb.append('\t\t\t\t\t}\n');
		sb.append('\t\t\t\t} catch (e:FuzzDetailError) {\n');
		sb.append('\t\t\t\t\tlog.push(4800 + e.code + e.detail);\n');
		sb.append('\t\t\t\t\tbreak;\n');
		sb.append('\t\t\t\t}\n');
		sb.append('\t\t\t}\n');
		sb.append('\t\t} catch (e:Exception) {\n');
		sb.append('\t\t\tlog.push(4900 + e.message.byteLength());\n');
		sb.append('\t\t}\n');
		sb.append('\t}\n');
		sb.append('\t// Position-sensitive rolling hash verifying exact LIFO defer and unwind ordering.\n');
		sb.append('\tvar traceHash = log.length;\n');
		sb.append('\tfor (idx in 0...log.length)\n');
		sb.append('\t\ttraceHash = ((traceHash * 31) ^ (log[idx] + idx * 7)) & 0x7FFFFFFF;\n');
		sb.append('\treturn Trace.step("deep_unwind", (traceHash ^ resAcc) & 0x7FFFFFFF);\n');
		sb.append('}\n\n');
	}
}
