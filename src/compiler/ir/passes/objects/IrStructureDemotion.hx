package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrTypeIds;
import compiler.ir.passes.nullability.IrNullableScalarFlow;

/**
 * Turns structure field accesses (`StructureGet`, `StructureSet`) back into what they mean (docs/design/STRUCTURE_VALUES.md):
 * when the object is exactly the record of the shape, the field read or written in place (split, when the record declares the
 * field as a flag and a payload), else the reader or writer the readers stage bound the access to (`IrStructureAccess.helper`). A stage that changes how a record stores a field demotes the accesses to it before it rewrites the field
 * ops, so a structure access that reaches a backend is always to a field stored as one slot of its own type.
 */
class IrStructureDemotion {
	public final scratch:IrPassScratch;

	/** The expansion of each access, by shape, field, kind and the field's storage: made once per build. */
	final templates:Map<String, IrBody> = [];

	public function new(scratch:IrPassScratch) {
		this.scratch = scratch;
	}

	/**
	 * How a shape's record stores one of its fields, as a number a stage's fact holds (`IrStructureAccess`): whether it is one
	 * slot of the access's own type (`plain`), and the scalar of a field stored split into a flag and a payload.
	 */
	public static function storageCode(plain:Bool, scalar:Null<IrType>):Int
		return (scalar == null ? 0 : (IrTypeIds.id(scalar) + 1) << 1) | (plain ? 1 : 0);

	public static inline function isPlain(code:Int):Bool
		return code & 1 != 0;

	static function scalarOf(code:Int):Null<IrType>
		return code >> 1 == 0 ? null : IrTypeIds.type((code >> 1) - 1);

	/**
	 * `fn` with the structure accesses `demotes` holds for (its body, the row) expanded; `fn` itself when there are none. `storage`
	 * gives the storage code of a shape's field.
	 */
	public function demote(fn:IrFunction, demotes:(IrBody, Int) -> Bool, storage:(String, String) -> Int,
			useScratch = true):IrFunction {
		if (!fn.mayContain(IrOpcode.StructureGet) && !fn.mayContain(IrOpcode.StructureSet))
			return fn;
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0 && !found) {
				found = isAccess(source.opcode(row)) && demotes(source, row);
				row = source.nextRow(row);
			}
		}
		if (!found)
			return fn;
		var editBuilder = useScratch ? scratch.bodyBuilder : null,
			edit = IrBodyEdit.open(source, editBuilder),
			body = edit.acquire(editBuilder),
			nextBlock = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= nextBlock)
				nextBlock = body.blockId(block) + 1;
		// An expansion moves the rows after the access into a new block after the copy, which this walk reaches in turn.
		var index = 0;
		while (index < body.blockCount()) {
			var row = body.firstRow(index);
			while (row >= 0 && !(isAccess(body.opcode(row)) && demotes(body, row)))
				row = body.nextRow(row);
			if (row >= 0)
				nextBlock = scratch.callExpansion.expand(body, index, row, template(body, row, storage), nextBlock,
					false, Unrecorded);
			index++;
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	public static inline function isAccess(opcode:IrOpcode):Bool
		return opcode == IrOpcode.StructureGet || opcode == IrOpcode.StructureSet;

	/** The shape of the structure the access at `row` of `body` reads or writes a field of. */
	public static function shape(body:IrBody, row:Int):String
		return switch body.valueType(body.operand(row, 0)) {
			case Structure(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError("A structure access on a value that is not a structure");
		};

	/** The type of the value the access at `row` of `body` reads or writes. */
	public static inline function accessedType(body:IrBody, row:Int):IrType
		return body.opcode(row) == IrOpcode.StructureSet
			? body.valueType(body.operand(row, 1)) : body.valueType(body.output(row));

	/**
	 * The access at `row` as a body `IrBodyCallExpansion` copies in its place: its arguments are the row's operands, and it
	 * returns the field's value, or nothing for a write.
	 */
	function template(body:IrBody, row:Int, storage:(String, String) -> Int):IrBody {
		var write = body.opcode(row) == IrOpcode.StructureSet,
			type = accessedType(body, row),
			shape = shape(body, row),
			field = IrStructureAccess.fieldName(body, row),
			helper = IrStructureAccess.helper(body, row),
			code = storage(shape, field),
			key = helper + "\u0001" + shape + "\u0001" + field + "\u0001" + code;
		var made = templates.get(key);
		if (made != null)
			return made;
		var b = new IrBuilder(),
			structure = b.argument("structure", Structure(SymbolTable.intern(shape))),
			value = write ? b.argument("value", type) : null,
			exact = b.createBlock(),
			other = b.createBlock(),
			record:IrType = Obj(SymbolTable.intern(shape)),
			scalar = IrNullableScalarFlow.inner(type) == null ? null : scalarOf(code);
		b.branch(b.exactTypeTest(structure, record), exact, other);
		b.select(exact);
		var object = b.exactCast(structure, record);
		if (value != null) {
			if (scalar == null)
				b.fieldSet(object, field, value);
			else
				IrNullableScalarFlow.writeSplit(b, object, field, scalar, value);
			b.returnValue(b.constVoid());
		} else
			b.returnValue(scalar == null ? b.fieldGet(object, field, type) : IrNullableScalarFlow.readSplit(b, object,
				field, scalar));
		b.select(other);
		var boxed = b.toDyn(structure), name = b.constString(field);
		if (value != null) {
			b.call(helper, [boxed, name, value], Void);
			b.returnValue(b.constVoid());
		} else
			b.returnValue(b.call(helper, [boxed, name], type));
		made = b.finish(key, value == null ? type : Void, Ordinary).encodedBody();
		templates.set(key, made);
		return made;
	}
}
