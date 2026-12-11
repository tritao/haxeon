import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrSymbol;
import compiler.ir.passes.cleanup.IrPostInlineCleanup;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

/**
 * Inlining a helper that takes a structure at a call passing a literal leaves the helper's accesses on the literal's record:
 * the post-inline cleanup reads and writes such a field in place (`IrStructureAccess.foldExactAccesses`), when the record
 * stores it as one slot of the access's type, and drops the conversion to the structure, so SRoA replaces the record by its
 * fields. A field stored otherwise, an object that is not exactly a record made here, and a structure that escapes keep what
 * they need.
 */
@:access(compiler.ir.model.IrBuilder)
class PostInlineStructureFoldMain {
	static function main():Void {
		foldsAndScalarizes();
		keepsOtherStorage();
		keepsInexactObjects();
		keepsEscapingStructures();
		Sys.println("PASS: the post-inline cleanup folds exact-receiver structure accesses to plain fields, and SRoA replaces the record");
	}

	static function objects():Array<IrObject> {
		var point:IrObject = {
			name: "Point",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [{name: "x", type: I32}, {name: "y", type: I32}]
		};
		var mixed:IrObject = {
			name: "Mixed",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [{name: "small", type: I8}, {name: "held", type: Obj("Held")}]
		};
		var held:IrObject = {
			name: "Held",
			base: null,
			isValue: true,
			interfaces: [],
			methods: [],
			fields: [{name: "v", type: I32}]
		};
		return [point, mixed, held];
	}

	/** Two writes and two reads of plain fields through the literal's structure: folded, then the record replaced. */
	static function foldsAndScalarizes():Void {
		var b = new IrBuilder(), a = b.argument("a", I32), c = b.argument("c", I32);
		var point = structureOf(b, b.newObject("Point"));
		set(b, point, "x", a);
		set(b, point, "y", c);
		b.returnValue(b.add(get(b, point, "x", I32), get(b, point, "y", I32)));
		var fn = b.finish("sum", I32, Ordinary), out = cleanup(fn);
		for (opcode in [
			IrOpcode.StructureGet,
			IrOpcode.StructureSet,
			IrOpcode.ToVirtual,
			IrOpcode.NewObject,
			IrOpcode.FieldGet,
			IrOpcode.FieldSet
		])
			expect(IrRows.count(out, opcode) == 0, 'a folded literal keeps no ${opcode.name()} row');
		var program = programOf([out]);
		IrVerifier.verify(program);
		expect(new IrInterpreter(program).run("sum", [20, 22]) == 42, "the scalarized literal computes the same sum");
	}

	/** A field stored at its own width, and one holding a value object, are no plain slot: their accesses stay. */
	static function keepsOtherStorage():Void {
		var b = new IrBuilder();
		var mixed = b.toVirtual(b.newObject("Mixed"), Structure("Mixed"));
		var small = get(b, mixed, "small", I32);
		get(b, mixed, "held", Obj("Held"));
		b.returnValue(small);
		var out = cleanup(b.finish("narrow", I32, Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureGet) == 2,
			"accesses to fields stored otherwise stay structure accesses");
		expect(IrRows.count(out, IrOpcode.NewObject) == 1, "a record whose structure is read stays");
	}

	/** An argument is no record made here: its accesses stay. */
	static function keepsInexactObjects():Void {
		var b = new IrBuilder(), point = b.argument("point", Structure("Point"));
		b.returnValue(get(b, point, "x", I32));
		var out = cleanup(b.finish("argument", I32, Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureGet) == 1, "an access to a structure argument stays");
	}

	/** A structure that is returned still folds its accesses, but keeps its record and the conversion. */
	static function keepsEscapingStructures():Void {
		var b = new IrBuilder(), a = b.argument("a", I32);
		var point = structureOf(b, b.newObject("Point"));
		set(b, point, "x", a);
		b.returnValue(point);
		var out = cleanup(b.finish("escaping", Structure("Point"), Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureSet) == 0, "an access to an escaping literal still folds");
		expect(IrRows.count(out, IrOpcode.FieldSet) == 1, "the folded write stays on the escaping record");
		expect(IrRows.count(out, IrOpcode.ToVirtual) == 1, "the conversion of an escaping literal stays");
		expect(IrRows.count(out, IrOpcode.NewObject) == 1, "an escaping record stays");
		IrVerifier.verify(programOf([out]));
	}

	static function cleanup(fn:IrFunction):IrFunction {
		var table = IrObjectTable.of([for (object in objects()) object.name => object]);
		var pass = new IrPostInlineCleanup(table, new IrPassScratch(), null, false, false);
		return pass.transform(fn, 0, new IrFactReader(pass, null, null));
	}

	static function programOf(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.objects = objects();
		program.functions = functions;
		return program;
	}

	/** A literal's structure value: its record converted, as IR generation makes it. */
	static function structureOf(b:IrBuilder, record:IrValue):IrValue
		return b.toVirtual(record, Structure("Point"));

	static function get(b:IrBuilder, structure:IrValue, field:String, type:IrType):IrValue {
		var out = b.temporary(type), rows = b.writable();
		rows.unaryAux(IrOpcode.StructureGet, out, structure,
			rows.symbolPair(IrSymbol.of(field), IrSymbol.of(IrStructureAccess.helperName(false, type))),
			IrBuilder.position());
		return out;
	}

	static function set(b:IrBuilder, structure:IrValue, field:String, value:IrValue):Void {
		var rows = b.writable();
		rows.store(IrOpcode.StructureSet, [structure, value],
			rows.symbolPair(IrSymbol.of(field), IrSymbol.of(IrStructureAccess.helperName(true, value.type))),
			IrBuilder.position());
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
