import compiler.Frontend;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrValueId;

class LoopBoundsMain {
	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function count(source:String, name:String):Int {
		var program = Frontend.compile(source + " function main():Int return 0;"),
			found:Null<IrFunction> = null;
		for (fn in program.functions)
			if (fn.name == Frontend.functionName(name))
				found = fn;
		if (found == null)
			throw "missing function " + name;
		var before = IrBodyCodec.encode(found),
			body = found.body,
			proof = new IrLoopBounds(new IrLoopBoundsTables(IrLoopBounds.pureNativeCalls(program.natives)), body,
				new IrBodyGraph().reset(body)),
			result = 0;
		for (block in 0...body.blockCount())
			for (row in IrRows.instructions(found, block))
				if (body.opcode(row) == IrOpcode.ArrayGet
					&& proof.proven(body.operand(row, 0), body.operand(row, 1), body.blockId(block)))
					result++;
		expect(before.compare(IrBodyCodec.encode(found)) == 0, "analysis mutated " + name);
		return result;
	}

	static function testCountedLoopTrips():Void {
		for (limit in ["1", "(n & 1)", "(1 & n)", "2", "n"]) {
			var source = 'function scan(n:Int):Int { var s = 0; for (i in 0...$limit) s += i; return s; }';
			var program = Frontend.compile(source + " function main():Int return scan(2);");
			var checked = false;
			for (fn in program.functions)
				if (fn.name == Frontend.functionName("scan")) {
					var body = fn.body;
					var bounds = new IrLoopBounds(new IrLoopBoundsTables([]), body, new IrBodyGraph().reset(body));
					expect(bounds.atMostOneIteration(0) == (limit != "2" && limit != "n"), 'trip bound for $limit');
					checked = true;
				}
			expect(checked, "missing scan");
		}
	}

	static function main():Void {
		testCountedLoopTrips();
		expect(count("function scan(a:Array<Int>):Int { var n = 0; for (i in 0...a.length) n += a[i]; return n; }",
			"scan") == 1,
			"recognize the pre-increment induction and separate guard block of counted loops");
		expect(count("function scan(a:Array<Int>):Int { var n = 0; for (i in 2...a.length) n += a[i]; return n; }",
			"scan") == 1,
			"nonzero nonnegative loop start");
		expect(count("function scan(a:Array<Int>):Int { var n = 0; for (i in -1...a.length) n += a[i]; return n; }",
			"scan") == 0,
			"negative start cannot use signed upper bound alone");
		expect(count("function scan(a:Array<Int>):Int { var n = 0; for (x in a) n += x; return n; }", "scan") == 1,
			"an array for-in counts from -1 and tests the incremented index against the length");
		expect(count("function resize(a:Array<Int>):Void { a.pop(); } function scan(a:Array<Int>):Int { var n = 0; for (x in a) { resize(a); n += x; } return n; }",
			"scan") == 0,
			"an array for-in whose body may resize the array keeps its check");
		expect(count("function scan(a:Array<Int>):Int { var n = 0; for (i in 0...a.length) for (j in (i + 1)...a.length) n += a[i] + a[j]; return n; }",
			"scan") == 2,
			"nested nbody-style start has a dominating nonnegative outer range");
		expect(count("function scan(a:Array<Int>, n:Int):Int { var sum = 0; for (i in 0...n) sum += a[i]; return sum; }",
			"scan") == 0,
			"unrelated numeric bound is not proof of array length");
		expect(count("function scan(a:Array<Int>):Int { var n = a[0]; for (i in 0...a.length) n += a[i]; return n; }",
			"scan") == 1,
			"access before the dominating guard retains its check");
		expect(count("function resize(a:Array<Int>):Void { a[20] = 7; } function scan(a:Array<Int>):Int { var n = 0; for (i in 0...a.length) { resize(a); n += a[i]; } return n; }",
			"scan") == 0,
			"unknown call can resize aliases");
		expect(count("function scan(a:Array<Int>, b:Array<Int>):Int { var n = 0; for (i in 0...a.length) { b[0] = 1; n += a[i]; } return n; }",
			"scan") == 1,
			"an array write through an alias only grows the array, which keeps the proof");
		expect(count("function scan(a:Array<Int>):Int { var n = 0; try { for (i in 0...a.length) n += a[i]; } catch (e:Dynamic) { n = 1; } return n; }",
			"scan") == 0,
			"handler edges do not inherit loop facts");
		expect(count("function resize(a:Array<Int>):Void { a.pop(); } function scan(a:Array<Int>):Int { var limit=a.length; resize(a); var sum=0; for(i in 0...limit) sum+=a[i]; return sum; }",
			"scan") == 0,
			"captured length invalidated before loop entry must retain checks");
		expect(count("function scan(a:Array<Int>, alias:Array<Int>):Int { var limit=a.length; alias[20]=7; var sum=0; for(i in 0...limit) sum+=a[i]; return sum; }",
			"scan") == 1,
			"a preheader write through an alias only grows the array, which keeps the captured length a bound");
		expect(count("function resize(a:Array<Int>):Void { a.pop(); } function scan(a:Array<Int>):Int { resize(a); var sum=0; for(i in 0...a.length) sum+=a[i]; return sum; }",
			"scan") == 1,
			"a fresh length read after resizing still proves the loop access");
		// A proof holds for one array value: an array read again from an element each time, which the loop replaces, is not it.
		expect(count("function scan(arrs:Array<Array<Int>>):Int { var n = 0; for (i in 0...arrs[0].length) { arrs[0] = [7]; n += arrs[0][i]; } return n; }",
			"scan") == 0,
			"an inner array replaced through an element write and read again keeps its checks");
		expect(count("function scan(arrs:Array<Array<Int>>):Int { var n = 0, i = 0; while (i < arrs[0].length) { arrs[0] = [7]; n += arrs[0][i]; i++; } return n; }",
			"scan") == 0,
			"a length tested on one read of an element does not prove an access through another");
		expect(count("function scan(a:Array<Int>, alias:Array<Int>):Int { var n = 0; for (i in 0...a.length) { n += a[i]; alias.pop(); } return n; }",
			"scan") == 0,
			"an array shrunk through an alias in the loop keeps its checks");
		var pure = '@:hlNative("haxeon_runtime", "__math_sqrt") extern function root(x:Float):Float; '
			+ 'function scan(a:Array<Float>):Float { var n = 0.0; for (i in 0...a.length) n += root(a[i]); return n; }';
		expect(count(pure, "scan") == 1, "known scalar math native cannot resize an array");
		expect(count(StringTools.replace(pure, '"haxeon_runtime"', '"foreign"'), "scan") == 0,
			"purity requires the actual ABI binding");
		Sys.println("PASS: counted-loop census recognizes emitted IR and rejects invalidating effects");
	}
}
