package compiler.ir.passes.scalars;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrPosition;

/** The HashLink frame storage a call's results come back through: result areas and native frame bytes. */
class IrHlFrameStorage {
	/**
	 * The results of a call of a scalar clone come back through one area in the caller's frame rather than one reference per
	 * leaf: `RESULT_AREA(size)` makes it (HashLink's `OStackArea`), the callee stores leaf `i` at offset `i * SLOT_BYTES`
	 * before it returns (`AREA_STORE(area, offset, value)`), and the caller loads it back (`AREA_LOAD(area, offset)`).
	 */
	public static inline final RESULT_AREA = "$hl:result-area";

	public static inline final AREA_STORE = "$hl:area-store";

	/**
	 * `FRAME_BYTES(size)`: a `RawPtr` to `size` bytes in this frame (`RawPtr.frameBytes`), made as a result area is, which
	 * native code writes into during a call. Unlike a result area it is a plain pointer, so no pass promotes it.
	 */
	public static inline final FRAME_BYTES = "$hl:frame-bytes";
	public static inline final AREA_LOAD = "$hl:area-load";

	/** The bytes each leaf takes in a result area, whatever its type: a word. */
	public static inline final SLOT_BYTES = 8;

	static inline final AREA_TYPE_NAME = "$hl:result-area";

	/** The type of a result area: HashLink bytes, distinct in the IR so a private callable ABI is recognised by it. */
	public static final AREA:IrType = Abstract(SymbolTable.intern(AREA_TYPE_NAME));

	/**
	 * The int constant `value` in `body`, made once at the start of its entry block and found there after (`made` holds what was
	 * made, by value): the offsets of a function's result areas are the same few constants at every call.
	 */
	public static function entryConstant(body:compiler.ir.IrBody, made:Map<Int, compiler.ir.IrValueId>,
			value:Int):compiler.ir.IrValueId {
		var known = made.get(value);
		if (known != null)
			return known;
		var output = body.newValue("$hl:offset", body.typeId(I32));
		body.beginRow();
		body.linkBefore(0, body.firstRow(0),
			body.endRow(compiler.ir.IrOpcode.ConstInt, output, value,
			compiler.ir.IrPosition.generated("result-area")));
		made.set(value, output);
		return output;
	}

	public static function isArea(type:IrType):Bool
		return switch type {
			case Abstract(nameSym): var name = nameSym.name();
				name == AREA_TYPE_NAME;
			default: false;
		};
}
