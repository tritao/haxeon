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
 * they need. A structure merged by phis whose inputs are all such literals of one shape folds as well, on a phi of the records
 * (`IrExactValues.materializeRecord`), and SRoA then replaces a web of record phis read only for fields by phis of the fields.
 */
@:access(compiler.ir.model.IrBuilder)
class PostInlineStructureFoldMain {
	static function main():Void {
		foldsAndScalarizes();
		keepsOtherStorage();
		keepsInexactObjects();
		keepsEscapingStructures();
		foldsPhiWebs();
		foldsLoopPhiWebs();
		foldsConversionsOfRecordPhis();
		writesThroughPhiWebs();
		keepsInexactPhiWebs();
		keepsNullablePhiWebs();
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

	/**
	 * A literal made in each branch and merged by a phi (`var p = cond ? {x: a} : {x: c}; p.x + p.y`): the reads fold onto a
	 * phi of the records, the structure phi and the conversions go, and SRoA replaces both records by their fields.
	 */
	static function foldsPhiWebs():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			a = b.argument("a", I32),
			c = b.argument("c", I32),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var first = literal(b, a, c);
		b.jump(merge);
		b.select(right);
		var second = literal(b, c, b.constInt(100));
		b.jump(merge);
		b.select(merge);
		var point = b.phi(Structure("Point"), [{block: left.id, value: first}, {block: right.id, value: second}]);
		b.returnValue(b.add(get(b, point, "x", I32), get(b, point, "y", I32)));
		var out = cleanup(b.finish("joined", I32, Ordinary));
		for (opcode in [
			IrOpcode.StructureGet,
			IrOpcode.StructureSet,
			IrOpcode.ToVirtual,
			IrOpcode.NewObject,
			IrOpcode.FieldGet,
			IrOpcode.FieldSet
		])
			expect(IrRows.count(out, opcode) == 0, 'literals merged by a phi keep no ${opcode.name()} row');
		var program = programOf([out]);
		IrVerifier.verify(program);
		var interpreter = new IrInterpreter(program);
		expect(interpreter.run("joined", [true, 20, 22]) == 42, "the left literal's fields are read after the join");
		expect(interpreter.run("joined", [false, 20, 22]) == 122, "the right literal's fields are read after the join");
	}

	/**
	 * A loop header's phi merging a literal made before the loop with one made in its body: a web of phis that read each other.
	 * The accesses fold onto record phis, SRoA replaces the record web by phis of its fields, and the program computes the same.
	 */
	static function foldsLoopPhiWebs():Void {
		var b = new IrBuilder(),
			n = b.argument("n", I32),
			entry = b.currentBlock(),
			header = b.createBlock(),
			body = b.createBlock(),
			exit = b.createBlock();
		var start = literal(b, b.constInt(0), b.constInt(1));
		var counts:Array<IrPhiInput> = [{block: entry.id, value: b.constInt(0)}],
			points:Array<IrPhiInput> = [{block: entry.id, value: start}];
		b.jump(header);
		b.select(header);
		var counted = b.phi(I32, counts), current = b.phi(Structure("Point"), points);
		b.branch(b.less(counted, n), body, exit);
		b.select(body);
		var step = b.add(counted, b.constInt(1));
		var next = literal(b, b.add(get(b, current, "x", I32), get(b, current, "y", I32)), step);
		counts.push({block: body.id, value: step});
		points.push({block: body.id, value: next});
		b.jump(header);
		b.select(exit);
		b.returnValue(get(b, current, "x", I32));
		var out = cleanup(b.finish("loop", I32, Ordinary));
		for (opcode in [
			IrOpcode.StructureGet,
			IrOpcode.ToVirtual,
			IrOpcode.NewObject,
			IrOpcode.FieldGet,
			IrOpcode.FieldSet
		])
			expect(IrRows.count(out, opcode) == 0, 'a loop\'s literal phi web keeps no ${opcode.name()} row');
		var program = programOf([out]);
		IrVerifier.verify(program);
		// (x, y): (0, 1), then (x + y, i + 1) five times: (1, 1), (2, 2), (4, 3), (7, 4), (11, 5).
		var result:Int = new IrInterpreter(program).run("loop", [5]);
		expect(result == 11, 'the folded loop computes the same (got $result)');
	}

	/**
	 * Records merged by a phi and converted to the structure after the join (`var r = cond ? new Point() : new Point(); var s:S
	 * = r`): the accesses fold onto the phi itself, which is already a record, and SRoA replaces the records.
	 */
	static function foldsConversionsOfRecordPhis():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var first = record(b, b.constInt(1), b.constInt(2));
		b.jump(merge);
		b.select(right);
		var second = record(b, b.constInt(30), b.constInt(40));
		b.jump(merge);
		b.select(merge);
		var records = b.phi(Obj("Point"), [{block: left.id, value: first}, {block: right.id, value: second}]);
		var point = structureOf(b, records);
		b.returnValue(b.add(get(b, point, "x", I32), get(b, point, "y", I32)));
		var out = cleanup(b.finish("converted", I32, Ordinary));
		for (opcode in [IrOpcode.StructureGet, IrOpcode.ToVirtual, IrOpcode.NewObject, IrOpcode.FieldGet])
			expect(IrRows.count(out, opcode) == 0, 'a converted record phi keeps no ${opcode.name()} row');
		var program = programOf([out]);
		IrVerifier.verify(program);
		var interpreter = new IrInterpreter(program);
		expect(interpreter.run("converted", [true]) == 3 && interpreter.run("converted", [false]) == 70,
			"the converted record phi reads each record's fields");
	}

	/**
	 * A write through a phi of literals folds onto the record phi, but the records alias it: SRoA keeps them, and the program
	 * reads what was written.
	 */
	static function writesThroughPhiWebs():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var first = literal(b, b.constInt(1), b.constInt(2));
		b.jump(merge);
		b.select(right);
		var second = literal(b, b.constInt(30), b.constInt(40));
		b.jump(merge);
		b.select(merge);
		var point = b.phi(Structure("Point"), [{block: left.id, value: first}, {block: right.id, value: second}]);
		set(b, point, "x", b.constInt(5));
		b.returnValue(b.add(get(b, point, "x", I32), get(b, point, "y", I32)));
		var out = cleanup(b.finish("written", I32, Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureSet) == 0 && IrRows.count(out, IrOpcode.StructureGet) == 0,
			"accesses through a phi of literals fold");
		expect(IrRows.count(out, IrOpcode.NewObject) == 2, "records written through their phi stay");
		var program = programOf([out]);
		IrVerifier.verify(program);
		var interpreter = new IrInterpreter(program);
		expect(interpreter.run("written", [true]) == 7 && interpreter.run("written", [false]) == 45,
			"a write through the record phi is read back");
	}

	/** A phi that merges a literal with null is no record: its access stays, which fails on null as a structure access does. */
	static function keepsNullablePhiWebs():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var made = literal(b, b.constInt(1), b.constInt(2));
		b.jump(merge);
		b.select(right);
		var none = b.constNull(Structure("Point"));
		b.jump(merge);
		b.select(merge);
		var point = b.phi(Structure("Point"), [{block: left.id, value: made}, {block: right.id, value: none}]);
		b.returnValue(get(b, point, "x", I32));
		var out = cleanup(b.finish("nullable", I32, Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureGet) == 1,
			"an access to a phi merging null stays a structure access");
		expect(IrRows.count(out, IrOpcode.NewObject) == 1, "the literal merged with null stays");
		IrVerifier.verify(programOf([out]));
	}

	/** A phi that merges a literal with a structure argument is no record made here: its accesses stay, on the structure. */
	static function keepsInexactPhiWebs():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			other = b.argument("other", Structure("Point")),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var made = literal(b, b.constInt(1), b.constInt(2));
		b.jump(merge);
		b.select(right);
		b.jump(merge);
		b.select(merge);
		var point = b.phi(Structure("Point"), [{block: left.id, value: made}, {block: right.id, value: other}]);
		set(b, point, "y", b.constInt(3));
		b.returnValue(get(b, point, "x", I32));
		var out = cleanup(b.finish("mixed", I32, Ordinary));
		expect(IrRows.count(out, IrOpcode.StructureGet) == 1,
			"a read of a phi merging an argument stays a structure access");
		expect(IrRows.count(out, IrOpcode.StructureSet) == 1,
			"a write to a phi merging an argument stays a structure access");
		expect(IrRows.count(out, IrOpcode.ToVirtual) == 1, "the literal's conversion stays");
		expect(IrRows.count(out, IrOpcode.NewObject) == 1, "the literal's record stays");
		IrVerifier.verify(programOf([out]));
	}

	/** A literal of `Point`: its record made, its fields written, then converted to the structure, as IR generation makes it. */
	static function literal(b:IrBuilder, x:IrValue, y:IrValue):IrValue
		return structureOf(b, record(b, x, y));

	/** A record of `Point` made with its fields written. */
	static function record(b:IrBuilder, x:IrValue, y:IrValue):IrValue {
		var made = b.newObject("Point");
		b.fieldSet(made, "x", x);
		b.fieldSet(made, "y", y);
		return made;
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
