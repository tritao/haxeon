import compiler.Frontend;
import sys.io.File;

/**
 * A `@:generic` class is made once per layout of its arguments: every reference argument of a parameter that only holds it
 * (`HashMap<String, Apple>`, `HashMap<String, Pear>`, `HashMap<String, String>`) shares one class, its parameter
 * `runtime.SharedReference`, while `Int`, `Float` and each struct keep a class of their own with the value unboxed, and
 * `Dynamic`, which may hold a boxed number, one of its own. A constrained parameter (`K:Hashable`) stays exact, and so does one
 * the class holds in a function type or passes to a class that keeps it exact, and a `HashMap` a `Map` would keep its entries
 * in (any `HashMap<Shelf, V>`, as `Map<Shelf, V>` is one), which the map's lowering reads at the map's own types. The program
 * (tests/programs/generic-reference-sharing.hx) checks the shared code's behavior on each target.
 */
class GenericReferenceSharingMain {
	static function main():Void {
		var program = Frontend.compile(File.getContent("tests/programs/generic-reference-sharing.hx"));
		// A store into an array of shared references says so (`IrBody.SHARED_REFERENCE_STORAGE`), as generated IR may.
		var declarations = [for (object in program.objects) object.name => object];
		for (fn in program.functions)
			compiler.ir.verify.IrVerifier.verifyTargetFree(fn, declarations);
		var made:Array<String> = [];
		for (object in program.objects) {
			var at = object.name.indexOf("$owner:");
			if (at >= 0 && made.indexOf(object.name.substr(at)) < 0)
				made.push(object.name.substr(at));
		}
		made.sort(Reflect.compare);
		expect(made, "$owner:Slot", ["[layout]<Int>", "[shape]<abstract:runtime.SharedReference<>>"]);
		// `Dynamic` may hold a boxed number, and an `Array<Dynamic>` view numbers, so it keeps a class of its own.
		expect(made, "$owner:Holder", ["[layout]<Dynamic>", "[shape]<abstract:runtime.SharedReference<>>"]);
		expect(made, "$owner:Listed", ["[layout]<Dynamic>", "[shape]<abstract:runtime.SharedReference<>>"]);
		// A parameter held in a function type, or as the argument of a class that keeps it exact, is kept exact.
		expect(made, "$owner:Judge", ["[layout]<Dynamic>", "[layout]<class:Apple<>>"]);
		expect(made, "$owner:Boxed", ["[layout]<Dynamic>", "[layout]<class:Apple<>>"]);
		expect(made, "$owner:Chain", ["[layout]<class:Apple<>>"]);
		expect(made, "$owner:std.collections.HashMap", [
			"[layout,layout]<String,Float>",
			"[layout,layout]<String,Int>",
			"[layout,layout]<String,class:Cell<>>",
			"[layout,layout]<enum:Shelf<>,class:Apple<>>",
			"[layout,layout]<enum:Shelf<>,class:Pear<>>",
			"[layout,shape]<String,abstract:runtime.SharedReference<>>"
		]);
		Sys.println("PASS: @:generic classes share one specialization for reference arguments");
		readsSharedReferencesInPlace();
	}

	static final VALUE_ARRAY_AND_SHARED_MAP =
		"import std.collections.HashMap;
@:value class Point {
	public var x:Int;
	public var y:Int;
	public function new(x:Int, y:Int) { this.x = x; this.y = y; }
}
class Apple {
	public final weight:Int;
	public function new(weight:Int) this.weight = weight;
}
class Main {
	static function grow(points:Array<Point>, n:Int):Array<Point> {
		for (i in 0...n)
			points.push(new Point(i, n));
		return points;
	}
	static function main() {
		var points = grow([], Std.random(4) + 1);
		var apples = new HashMap<String, Apple>();
		apples.set(\"a\", new Apple(points[0].x));
		apples.set(\"b\", new Apple(points.length));
		var apple = apples.get(\"a\");
		trace(apple == null ? 0 : apple.weight);
	}
}";

	/**
	 * The shared map's value array holds references only (`IrBody.SHARED_REFERENCE_STORAGE`), so its reads and writes stay
	 * in place on HashLink even though the program has value arrays (`Array<Point>`), whose rewrite sends every
	 * other `Array<Dynamic>` access through the storage dispatch of `__array_get_any` / `__array_set_any`.
	 */
	static function readsSharedReferencesInPlace():Void {
		var program = Frontend.compile(VALUE_ARRAY_AND_SHARED_MAP, "hl", compiler.ir.pipeline.TargetProfile.hashLink),
			inPlace = 0,
			functions = 0;
		compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewriteAll(program, 64,
			compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget.HashLink);
		for (fn in program.functions) {
			if (fn.name.indexOf("std.collections.HashMap") < 0 || fn.name.indexOf("runtime.SharedReference") < 0)
				continue;
			functions++;
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case compiler.ir.model.IrOpcode.ArrayGet | compiler.ir.model.IrOpcode.ArraySet
							if (body.aux(row) & compiler.ir.model.IrBody.SHARED_REFERENCE_STORAGE != 0):
							inPlace++;
						case compiler.ir.model.IrOpcode.Call:
							var name = body.symbol(row).name;
							if (name == "__array_get_any" || name == "__array_set_any")
								throw '${fn.name} reads its shared references through $name';
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
		if (functions == 0 || inPlace == 0)
			throw 'expected in-place shared-reference accesses in the shared HashMap, found $inPlace in $functions functions';
		Sys.println('PASS: a shared HashMap reads its values in place beside value arrays ($inPlace accesses)');
	}

	/** Fails unless the owner specializations of `owner` in `made` are exactly `expected`, by their policies and arguments. */
	static function expect(made:Array<String>, owner:String, expected:Array<String>):Void {
		var found = [for (name in made) if (StringTools.startsWith(name, owner + "[")) name.substr(owner.length)];
		if (found.join(" ") != expected.join(" "))
			throw '$owner: expected ${expected.join(" ")}, made ${found.join(" ")}';
	}
}
