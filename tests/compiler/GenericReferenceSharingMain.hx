import compiler.Frontend;
import sys.io.File;

/**
 * A `@:generic` class is made once per layout of its arguments: every reference argument of a parameter that only holds it
 * (`HashMap<String, Apple>`, `HashMap<String, Pear>`, `HashMap<String, String>`) shares one class, its parameter
 * `runtime.SharedReference`, while `Int`, `Float` and each struct keep a class of their own with the value unboxed, and
 * `Dynamic`, which may hold a boxed number, one of its own. A constrained parameter (`K:Hashable`) stays exact, and so does one
 * the class holds in a function type or passes to a class that keeps it exact. A `Map` of references keeps its entries in the
 * same shared class as a `HashMap` of them (`Map<Shelf, Pear>` and `HashMap<Shelf, Apple>` are one `HashMap<Shelf,
 * SharedReference>`, as `RuntimeType.mapStoredValue` stores them); the standard library's `Map<Int, V>` of references is
 * another (`HashMap<Int, SharedReference>`). The program
 * (tests/programs/generic-reference-sharing.hx) checks the shared code's behavior on each target.
 */
class GenericReferenceSharingMain {
	static function main():Void {
		var source = File.getContent("tests/programs/generic-reference-sharing.hx");
		// Generated IR names nothing only a target or later pass makes, whatever its arrays of shared references.
		var typed = Frontend.type(source),
			bare = compiler.ir.gen.IrGenerator.forProgram(typed),
			generatedObjects = compiler.ir.pipeline.IrProgramAssembler.objectsFrom(bare, typed),
			generator = bare.withObjects(generatedObjects),
			declarations = compiler.ir.IrObjectTable.of([for (object in generatedObjects) object.name => object]);
		for (typedFunction in typed.functions)
			compiler.ir.IrVerifier.verifyTargetFree(generator.generateFunction(typedFunction), declarations);
		var program = Frontend.compile(source);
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
			"[layout,shape]<Int,abstract:runtime.SharedReference<>>",
			"[layout,shape]<String,abstract:runtime.SharedReference<>>",
			"[layout,shape]<enum:Shelf<>,abstract:runtime.SharedReference<>>"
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
	 * The shared map's value array is an array of shared references (`IrType.SharedRef`), never an `Array<Dynamic>`: on
	 * HashLink, whose reference storage is uniform (`TargetProfile.uniformReferenceStorage`), every access and change of it is a
	 * reference array's (`ArrayGet`, `ArraySet`, `__array_push_ref`, `__array_resize_ref`), even though the program has value
	 * arrays (`Array<Point>`), whose rewrite sends every `Array<Dynamic>` access through the storage dispatch of the natives of
	 * any storage (`__array_<operation>_any`). On Wasm, whose storage is typed by its element, they dispatch on the storage.
	 */
	static function readsSharedReferencesInPlace():Void {
		var hashLink = sharedMapAccesses(compiler.ir.pipeline.TargetProfile.hashLink);
		if (hashLink.any.length > 0)
			throw 'the shared HashMap calls ${hashLink.any.join(", ")} on HashLink';
		for (expected in ["ArrayGet", "ArraySet", "__array_push_ref", "__array_resize_ref"])
			if (hashLink.direct.indexOf(expected) < 0)
				throw 'the shared HashMap has no $expected of its shared references on HashLink: ${hashLink.direct.join(", ")}';
		var wasm = sharedMapAccesses(compiler.ir.pipeline.TargetProfile.wasm);
		for (expected in ["__array_get_any", "__array_set_any", "__array_push_any"])
			if (wasm.any.indexOf(expected) < 0)
				throw 'the shared HashMap does not dispatch through $expected on Wasm: ${wasm.any.join(", ")}';
		Sys.println('PASS: a shared HashMap accesses its values in place beside value arrays (${hashLink.direct.join(", ")})');
	}

	/**
	 * The accesses of the shared `HashMap<String, SharedReference>` to its arrays of shared references, after `profile`'s target
	 * lowering and the value-array rewrite: the reference array operations it makes (`direct`) and the natives of any storage it
	 * calls (`any`), each once.
	 */
	static function sharedMapAccesses(profile:compiler.ir.pipeline.TargetProfile):{
		direct:Array<String>,
		any:Array<String>
	} {
		var program = Frontend.compile(VALUE_ARRAY_AND_SHARED_MAP, "hl", profile),
			lowering = new compiler.ir.passes.IrTargetLowering(profile,
				compiler.ir.IrProgramIndex.of(program), false),
			direct:Array<String> = [],
			any:Array<String> = [];
		var reader = new compiler.ir.reuse.IrFactReader(lowering, null, null);
		program.functions = [for (fn in program.functions) lowering.transform(fn, 0, reader)];
		compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewriteAll(program, 64,
			compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget.HashLink);
		function note(list:Array<String>, name:String):Void
			if (list.indexOf(name) < 0)
				list.push(name);
		for (fn in program.functions) {
			if (fn.name.indexOf("std.collections.HashMap") < 0 || fn.name.indexOf("runtime.SharedReference") < 0)
				continue;
			var body = fn.encodedBody();
			for (row in body.rows()) {
				var opcode = body.opcode(row);
				if (opcode != compiler.ir.IrOpcode.ArrayGet && opcode != compiler.ir.IrOpcode.ArraySet
					&& opcode != compiler.ir.IrOpcode.Call || body.operandCount(row) == 0)
					continue;
				var array = body.valueType(body.operand(row, 0));
				if (opcode == compiler.ir.IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_any")
						&& (array.match(Array(SharedRef | Dyn))))
						note(any, name);
					else if (StringTools.startsWith(name, "__array_") && array.match(Array(SharedRef)))
						note(direct, name);
				} else {
					var access = opcode == compiler.ir.IrOpcode.ArrayGet ? "ArrayGet" : "ArraySet";
					if (array.match(Array(SharedRef)))
						note(direct, access);
					else if (array.match(Array(Dyn)))
						note(any, access + " of an Array<Dynamic>");
				}
			}
		}
		direct.sort(Reflect.compare);
		any.sort(Reflect.compare);
		return {direct: direct, any: any};
	}

	/** Fails unless the owner specializations of `owner` in `made` are exactly `expected`, by their policies and arguments. */
	static function expect(made:Array<String>, owner:String, expected:Array<String>):Void {
		var found = [for (name in made) if (StringTools.startsWith(name, owner + "[")) name.substr(owner.length)];
		if (found.join(" ") != expected.join(" "))
			throw '$owner: expected ${expected.join(" ")}, made ${found.join(" ")}';
	}
}
