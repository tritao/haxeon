import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.objects.IrClassIds;

/** `ClassId` and the persistent class ids (docs/design/INTERFACE_VALUES.md): the instruction verifies, round trips and runs, and the ids are stable. */
class ClassIdMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		ids();
		instruction();
		Sys.println("PASS: class ids are deterministic, persistent and never reused live, in preorder of the class tree otherwise; ClassId verifies, round trips and interprets");
	}

	static function ids():Void {
		// Cold: by name, whatever order the classes arrive in.
		var first = IrClassIds.assign(null, ["Gamma", "Alpha", "Beta"]),
			second = IrClassIds.assign(null, ["Beta", "Gamma", "Alpha"]);
		for (name in ["Alpha", "Beta", "Gamma"])
			expect(first.ids.get(name) == second.ids.get(name),
				"a cold build assigns the same ids whatever the order of the classes");
		expect(first.ids.get("Alpha") == 0 && first.ids.get("Beta") == 1 && first.ids.get("Gamma") == 2,
			"ids follow the name order");
		// Warm: a class keeps its id, a new class takes the next one (by name among the new), a removed class leaves a hole.
		var edited = IrClassIds.assign(first, ["Gamma", "Beta", "Delta", "Aardvark"]);
		expect(edited.ids.get("Gamma") == 2 && edited.ids.get("Beta") == 1, "a class keeps its id");
		expect(edited.ids.get("Aardvark") == 3 && edited.ids.get("Delta") == 4,
			"new classes take the next ids in name order, not before the existing ones");
		expect(edited.ids.get("Alpha") == 0, "a removed class's id stays taken");
		// A removed class that comes back is not given its old id's neighbours, and a later class never takes a burnt id.
		var later = IrClassIds.assign(edited, ["Gamma", "Beta", "Delta", "Aardvark", "Omega"]);
		expect(later.ids.get("Omega") == 5 && later.next == 6, "the next id only grows");
		var again = IrClassIds.assign(IrClassIds.assign(null, ["Alpha"]), ["Beta"]);
		expect(again.ids.get("Alpha") == 0 && again.ids.get("Beta") == 1,
			"an id given earlier in the session is not reused");
		numbered();
	}

	static function object(name:String, ?base:String, isValue = false):IrObject
		return {
			name: name,
			isValue: isValue,
			base: base,
			interfaces: [],
			fields: [],
			methods: []
		};

	static final ALL:String->Bool = _ -> true;

	static function subtree(state:IrClassIdState, name:String):Null<IrClassRange> {
		var subtrees = state.subtrees;
		return subtrees == null ? null : subtrees.get(name);
	}

	/**
	 * A build that keeps no running objects: its ids are a fresh build's, in preorder of the class tree, so a class's subclasses have the
	 * ids after it.
	 */
	static function numbered():Void {
		var tree = [
			object("Zeta"),
			object("Dog", "Animal"),
			object("Animal"),
			object("Cat", "Animal"),
			object("Point", null, true)
		],
			first = IrClassIds.numberClasses(null, tree, ALL);
		expect(first.ids.get("Animal") == 0 && first.ids.get("Cat") == 1 && first.ids.get("Dog") == 2
			&& first.ids.get("String") == 3 && first.ids.get("Zeta") == 4 && !first.ids.exists("Point")
			&& first.next == 5,
			"classes are numbered in preorder of the tree, roots and subclasses by name, values take none");
		var animals = subtree(first, "Animal");
		expect(animals != null && animals.first == 0 && animals.end == 3,
			"a class's subtree is the ids of it and the classes under it");
		expect(IrClassIds.numberClasses(first, tree, ALL) == first,
			"the same tree keeps last build's numbering, without a new one");
		var moved = [object("Zeta", "Animal"), object("Dog", "Animal"), object("Animal"), object("Cat", "Animal")];
		expect(IrClassIds.numberClasses(first, moved, ALL).ids.get("Zeta") == 3,
			"a class given another base is numbered again, under its new base");
		// A base no code creates takes no id, and its created subclasses still follow one another.
		var made = [
			object("$lambda-env:Main.run:run#0"),
			object("$cell:run:count"),
			object("$generic:$owner:Box[raw]<Int>")
		],
			extended = IrClassIds.numberClasses(first, tree.concat(made), ALL);
		for (name => id in first.ids)
			expect(extended.ids.get(name) == id, "a closure or a specialization moves no declared class's id");
		expect(extended.next == first.next + 1, "what a closure captures takes no id");
		var created = IrClassIds.numberClasses(null, tree, name -> name != "Animal");
		expect(!created.ids.exists("Animal") && created.ids.get("Cat") == 0 && created.ids.get("Dog") == 1
			&& created.ids.get("String") == 2, "an uncreated base leaves its subclasses one range");
		var uncreated = subtree(created, "Animal");
		expect(uncreated != null && uncreated.first == 0 && uncreated.end == 2,
			"an uncreated base's subtree is its subclasses' ids");
		expect(IrClassIds.numberClasses(first, tree, name -> name != "Animal").ids.get("Cat") == 0,
			"a class no longer created is numbered again");
		var live = IrClassIds.assign(IrClassIds.assign(null, ["String", "Zeta"]), ["String", "Zeta", "Animal"]);
		expect(IrClassIds.numberClasses(live, [object("Zeta"), object("Animal")], ALL).ids.get("Animal") == 0,
			"a live session's ids are numbered again, never kept");
	}

	static function program():IrProgram {
		var builder = new IrBuilder();
		var object = builder.newObject("Widget");
		var id = builder.classId(object);
		builder.returnValue(id);
		var program = new IrProgram("main");
		program.objects = [
			{
				name: "Widget",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			}
		];
		program.functions = [builder.finish("main", I32, Ordinary)];
		program.classIds = {ids: ["Widget" => 7], next: 8, ofProgram: false, parents: null, subtrees: null};
		return program;
	}

	static function instruction():Void {
		var original = program();
		compiler.ir.IrVerifier.verify(original);
		expect(new IrInterpreter(original).run("main") == 7,
			"the interpreter returns the class id of the object's class");
		var decoded = compiler.ir.codec.CanonicalIrCodec.decode(compiler.ir.codec.CanonicalIrCodec.encode(original));
		expect(compiler.ir.codec.IrFunctionStateEquality.same(original.functions[0], decoded.functions[0]),
			"ClassId survives the canonical IR codec");
		// An id of a type that is not an I32 is refused.
		var bad = new IrBuilder();
		var made = bad.newObject("Widget");
		bad.classIdAs(made, Bool);
		bad.returnValue(bad.constInt(0));
		var broken = program();
		broken.functions = [bad.finish("main", I32, Ordinary)];
		var refused = false;
		try
			compiler.ir.IrVerifier.verify(broken)
		catch (_:Dynamic)
			refused = true;
		expect(refused, "a class id whose output is not an I32 is refused");
	}
}
