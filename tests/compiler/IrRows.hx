import compiler.ir.model.Ir.IrIntrinsic;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;

/** What the tests ask of a function's rows: the rows of an opcode, how many pass a test, and what a block holds. */
class IrRows {
	/** The rows of `fn` of `opcode`, in layout order, terminators included. */
	public static function of(fn:IrFunction, opcode:IrOpcode):Array<Int> {
		var body = fn.encodedBody();
		return [for (row in body.rows()) if (body.opcode(row) == opcode) row];
	}

	/** How many rows of `fn` are of `opcode` and, when `test` is given, pass it. */
	public static function count(fn:IrFunction, opcode:IrOpcode, ?test:(IrBody, Int) -> Bool):Int {
		var body = fn.encodedBody(), found = 0;
		for (row in body.rows())
			if (body.opcode(row) == opcode && (test == null || test(body, row)))
				found++;
		return found;
	}

	/** Whether a row of `fn` is of `opcode` and, when `test` is given, passes it. */
	public static function has(fn:IrFunction, opcode:IrOpcode, ?test:(IrBody, Int) -> Bool):Bool
		return count(fn, opcode, test) > 0;

	/** Whether a row of `fn` is of `opcode` and defines a value of `type`. */
	public static function defines(fn:IrFunction, opcode:IrOpcode, type:IrType):Bool
		return has(fn, opcode, (body, row) -> Type.enumEq(body.valueType(body.output(row)), type));

	/** Whether `fn` calls the function or native `callee` directly. */
	public static function calls(fn:IrFunction, callee:String):Bool
		return has(fn, IrOpcode.Call, (body, row) -> body.symbol(row).name == callee);

	/** The rows of `fn` that are the intrinsic `operation`, its types included. */
	public static function intrinsicRows(fn:IrFunction, operation:IrIntrinsic):Array<Int> {
		var body = fn.encodedBody();
		return [for (row in body.rows()) {
			var found = body.intrinsic(row);
			if (found != null && Type.enumEq(found, operation)) row;
		}];
	}

	/** The rows of the block at `index` of `fn`, its terminator left out. */
	public static function instructions(fn:IrFunction, index:Int):Array<Int> {
		var body = fn.encodedBody(), terminator = body.terminatorRow(index), rows = [], row = body.firstRow(index);
		while (row >= 0 && row != terminator) {
			rows.push(row);
			row = body.nextRow(row);
		}
		return rows;
	}

	/** The opcode of the terminator of the block at `index` of `fn`, or null when it has none. */
	public static function terminator(fn:IrFunction, index:Int):Null<IrOpcode> {
		var body = fn.encodedBody(), row = body.terminatorRow(index);
		return row < 0 ? null : body.opcode(row);
	}
}
