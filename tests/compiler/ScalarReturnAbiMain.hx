import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrSymbol;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

/**
 * Verifies HashLink's lower-overhead small-struct and nullable scalar return ABI:
 * - Leaf 0 of a value struct is returned directly in the call's return register (1-leaf structs need no result area;
 *   N-leaf structs allocate (N - 1) * 8 bytes and perform 2 * (N - 1) memory ops instead of 2 * N).
 * - Nullable scalars return their presence `Bool` directly and pass an 8-byte result area for the payload (2 memory ops
 *   instead of 4).
 * - Multi-block inlined callees returning through a result area have their areas promoted to SSA `Phi`s with zero
 *   remaining `RESULT_AREA` / `AREA_STORE` / `AREA_LOAD` calls.
 */
class ScalarReturnAbiMain {
	static final source =
		'
		struct Single {
			public final x:Int;
			public function new(x:Int) {
				this.x = x;
			}
		}

		struct Pair {
			public final a:Int;
			public final b:Int;
			public function new(a:Int, b:Int) {
				this.a = a;
				this.b = b;
			}
		}

		struct Span {
			public final file:String;
			public final start:Int;
			public final end:Int;
			public function new(file:String, start:Int, end:Int) {
				this.file = file;
				this.start = start;
				this.end = end;
			}
		}

		function makeSingle(x:Int):Single
			return new Single(x + 1);

		function makePair(a:Int, b:Int):Pair
			return new Pair(a + 1, b + 2);

		function makeSpan(file:String, start:Int, end:Int):Span
			return new Span(file, start, end);

		function maybePositive(x:Int):Null<Int>
			return x > 0 ? x * 2 : null;

		class Helper {
			public static inline function pickSpan(flag:Bool, a:Span, b:Span):Span {
				if (flag)
					return new Span(a.file, a.start + 1, a.end + 2);
				return new Span(b.file, b.start + 3, b.end + 4);
			}

			public static inline function pickNullable(flag:Bool, x:Int):Null<Int> {
				if (flag)
					return x + 10;
				return null;
			}
		}

		function useDirect(flag:Bool):Int {
			var s = makeSingle(10);
			var p = makePair(3, 4);
			var sp = makeSpan("abc", 2, 9);
			var n1 = maybePositive(5);
			var n2 = maybePositive(-1);
			var nv = (n1 == null ? 0 : n1) + (n2 == null ? 7 : n2);
			return s.x + p.a + p.b + sp.file.length + (sp.end - sp.start) + nv;
		}

		function useClosures():Int {
			var f1:Int->Single = makeSingle;
			var f2:(Int, Int)->Pair = makePair;
			var f3:(String, Int, Int)->Span = makeSpan;
			var s = f1(20);
			var p = f2(1, 2);
			var sp = f3("xy", 4, 10);
			return s.x + p.a + p.b + sp.file.length + (sp.end - sp.start);
		}

		function useInlinedBranches(flag:Bool):Int {
			var a = new Span("aa", 1, 5);
			var b = new Span("bbb", 2, 8);
			var chosen = Helper.pickSpan(flag, a, b);
			var opt = Helper.pickNullable(flag, 6);
			return chosen.file.length + chosen.start + chosen.end + (opt == null ? 1 : opt);
		}

		function main():Int
			return useDirect(true) + useClosures() + useInlinedBranches(true) + useInlinedBranches(false);
	';

	static function countAreaOps(body:IrBody):{areas:Int, stores:Int, loads:Int, maxSize:Int} {
		var makeSym = IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id,
			storeSym = IrSymbol.of(IrHlFrameStorage.AREA_STORE).id,
			loadSym = IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id;
		var areas = 0, stores = 0, loads = 0, maxSize = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var sym = body.aux(row);
					if (sym == makeSym) {
						areas++;
						var def = body.definingRow(body.operand(row, 0));
						if (def >= 0 && body.opcode(def) == IrOpcode.ConstInt && body.aux(def) > maxSize)
							maxSize = body.aux(def);
					} else if (sym == storeSym)
						stores++;
					else if (sym == loadSym)
						loads++;
				}
				row = body.nextRow(row);
			}
		}
		return {areas: areas, stores: stores, loads: loads, maxSize: maxSize};
	}

	static function findFunction(program:IrProgram, name:String):IrBody {
		for (fn in program.functions)
			if (fn.name == name)
				return fn.encodedBody();
		var names = [for (fn in program.functions) if (fn.name.indexOf("Main.") >= 0) fn.name];
		throw 'Missing function $name (have: ${names.join(", ")})';
	}

	static function main():Void {
		for (inlining in [false, true]) {
			var session = new Compiler("stdlib");
			session.configure("scalar-return-abi", "scalar-return-abi",
				compiler.backend.BackendTargets.defines("hl"));
			session.options = new CompileOptions({inlining: inlining, checkReuse: true});
			session.livePatching = false;
			session.developmentMetadata = false;
			session.update("Main.hx", source);
			var program = session.compile("Main").ir;
			IrVerifier.verify(program);

			if (!inlining) {
				// 1-leaf struct returns directly with zero result-area ops.
				var singleStats = countAreaOps(findFunction(program, IrScalarArguments.PREFIX + "Main.makeSingle"));
				if (singleStats.areas != 0 || singleStats.stores != 0 || singleStats.loads != 0)
					throw 'Expected 0 area ops for 1-leaf struct makeSingle, got $singleStats';

				// 2-leaf struct returns leaf 0 directly and stores only leaf 1 (1 store).
				var pairStats = countAreaOps(findFunction(program, IrScalarArguments.PREFIX + "Main.makePair"));
				if (pairStats.stores != 1)
					throw 'Expected 1 store for 2-leaf struct makePair, got $pairStats';

				// 3-leaf struct returns leaf 0 directly and stores leaves 1..2 (2 stores).
				var spanStats = countAreaOps(findFunction(program, IrScalarArguments.PREFIX + "Main.makeSpan"));
				if (spanStats.stores != 2)
					throw 'Expected 2 stores for 3-leaf struct makeSpan, got $spanStats';

				// useDirect calls makeSingle (0 areas), makePair (1 area, 8B, 1 load), makeSpan (1 area, 16B, 2 loads),
				// and maybePositive x2 (2 areas, 8B each, 2 loads) => 4 areas, maxSize 16, 5 loads.
				var directStats = countAreaOps(findFunction(program, "Main.useDirect"));
				if (directStats.areas != 4 || directStats.maxSize != 16 || directStats.loads != 5)
					throw 'Unexpected area ops in Main.useDirect: $directStats';

				// useClosures calls f1 (0 areas), f2 (1 area, 8B, 1 load), f3 (1 area, 16B, 2 loads) => 2 areas, maxSize 16, 3 loads.
				var closureStats = countAreaOps(findFunction(program, "Main.useClosures"));
				if (closureStats.areas != 2 || closureStats.maxSize != 16 || closureStats.loads != 3)
					throw 'Unexpected area ops in Main.useClosures: $closureStats';
			} else {
				// Multi-block inlined pickSpan and pickNullable must have their result areas promoted to SSA Phis!
				var inlinedStats = countAreaOps(findFunction(program, "Main.useInlinedBranches"));
				if (inlinedStats.areas != 0 || inlinedStats.stores != 0 || inlinedStats.loads != 0)
					throw 'Expected 0 area ops in Main.useInlinedBranches after multi-block promotion, got $inlinedStats';
			}

			// Expected value:
			// useDirect(true) = 11 + 4 + 6 + 3 + 7 + (10 + 7) = 48
			// useClosures() = 21 + 2 + 4 + 2 + 6 = 35
			// useInlinedBranches(true) = 2 + 2 + 7 + 16 = 27
			// useInlinedBranches(false) = 3 + 5 + 12 + 1 = 21
			// total = 131
			var got = new IrInterpreter(program).run("main");
			if (got != 131)
				throw 'Expected 131 from IrInterpreter (inlining=$inlining), got $got';

			HlValidator.validate(HlLower.lower(program));

			// Warm incremental edit with --check-reuse.
			session.update("Main.hx", StringTools.replace(source, "makeSingle(10)", "makeSingle(20)"));
			var warmed = session.compile("Main").ir;
			IrVerifier.verify(warmed);
			if (new IrInterpreter(warmed).run("main") != 141)
				throw 'Warm edit produced wrong result (inlining=$inlining)';
		}
		Sys.println("PASS: lower-overhead small-struct/nullable return ABI and multi-block result-area promotion");
	}
}
