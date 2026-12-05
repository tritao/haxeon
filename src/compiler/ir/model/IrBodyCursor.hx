package compiler.ir.model;

import compiler.ir.model.Ir.IrType;

/**
 * Where a pass that edits a body in place puts the rows it makes: in `body`, block `block` (an index), before row `before`, at
 * position `position` (by default `before`'s own).
 */
@:nullSafety(Strict)
class IrBodyCursor {
	public final body:IrBody;

	var block = 0;
	var before = -1;
	var position = IrPosition.generated("ir-body-cursor");

	public function new(body:IrBody)
		this.body = body;

	/** Makes rows before `row` of block `block`, at `row`'s position. */
	public function at(block:Int, row:Int):Void
		atPosition(block, row, body.position(row));

	public function atPosition(block:Int, row:Int, position:IrPosition):Void {
		this.block = block;
		before = row;
		this.position = position;
	}

	/** Makes a row of `opcode` with `output` (-1 for none), auxiliary field `aux` and `operands`, and links it here. */
	public function emit(opcode:IrOpcode, output:IrValueId, aux:Int, operands:Array<IrValueId>):Void {
		body.beginRow();
		for (operand in operands)
			body.pushOperand(operand);
		body.linkBefore(block, before, body.endRow(opcode, output, aux, position));
	}

	/**
	 * Puts a row of `opcode` with auxiliary field `aux` and `operands` in place of `row` of block `block`: it defines what `row`
	 * did, at its position. The cursor is left before the row after it.
	 */
	public function replace(block:Int, row:Int, opcode:IrOpcode, aux:Int, operands:Array<IrValueId>):Void {
		var next = body.nextRow(row);
		at(block, row);
		emit(opcode, body.output(row), aux, operands);
		body.removeRow(block, row);
		before = next;
	}

	/** A new value of the body, named `name`, of `type`. */
	public function value(name:String, type:IrType):IrValueId
		return body.newValue(name, body.typeId(type));
}
