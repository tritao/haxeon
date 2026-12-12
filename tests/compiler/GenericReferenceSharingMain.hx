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
		for (fn in program.functions)
			compiler.ir.verify.IrVerifier.verifyTargetFree(fn);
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
	}

	/** Fails unless the owner specializations of `owner` in `made` are exactly `expected`, by their policies and arguments. */
	static function expect(made:Array<String>, owner:String, expected:Array<String>):Void {
		var found = [for (name in made) if (StringTools.startsWith(name, owner + "[")) name.substr(owner.length)];
		if (found.join(" ") != expected.join(" "))
			throw '$owner: expected ${expected.join(" ")}, made ${found.join(" ")}';
	}
}
