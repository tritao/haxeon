import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.objects.IrClassIds;
import compiler.ir.tools.IrInterpreter;

/** `ClassId` and the persistent class ids (docs/design/INTERFACE_VALUES.md): the instruction verifies, round trips and runs, and the ids are stable. */
class ClassIdMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		ids();
		instruction();
		Sys.println("PASS: class ids are deterministic, persistent and never reused live, a function of the program otherwise; ClassId verifies, round trips and interprets");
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

	static function object(name:String, isValue = false):IrObject
		return {
			name: name,
			isValue: isValue,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};

	/** A build that keeps no running objects: its ids are a fresh build's, whatever the session numbered before. */
	static function numbered():Void {
		var first = IrClassIds.numberClasses(null, [object("Gamma"), object("Alpha"), object("Point", true)]);
		expect(first.ids.get("Alpha") == 0 && first.ids.get("Gamma") == 1 && first.ids.get("String") == 2
			&& !first.ids.exists("Point") && first.next == 3,
			"classes and the built-in ones are numbered by name, values take none");
		expect(IrClassIds.numberClasses(first, [object("Alpha"), object("Gamma")]) == first,
			"the same classes keep last build's numbering, without a new one");
		var added = IrClassIds.numberClasses(first, [object("Gamma"), object("Alpha"), object("Beta")]),
			fresh = IrClassIds.numberClasses(null, [object("Beta"), object("Alpha"), object("Gamma")]);
		for (name in ["String", "Alpha", "Beta", "Gamma"])
			expect(added.ids.get(name) == fresh.ids.get(name), "a class added warm gives the ids a fresh build gives");
		var removed = IrClassIds.numberClasses(added, [object("Gamma")]);
		expect(removed.ids.get("Gamma") == 0 && removed.ids.get("String") == 1 && removed.next == 2
			&& !removed.ids.exists("Alpha"),
			"a removed class leaves no hole");
		var live = IrClassIds.assign(IrClassIds.assign(null, ["String", "Gamma"]), ["String", "Gamma", "Alpha"]);
		expect(IrClassIds.numberClasses(live, [object("Gamma"), object("Alpha")]).ids.get("Alpha") == 0,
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
		program.classIds = {ids: ["Widget" => 7], next: 8, byName: false};
		return program;
	}

	static function instruction():Void {
		var original = program();
		compiler.ir.verify.IrVerifier.verify(original);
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
			compiler.ir.verify.IrVerifier.verify(broken)
		catch (_:Dynamic)
			refused = true;
		expect(refused, "a class id whose output is not an I32 is refused");
	}
}
