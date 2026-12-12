package compiler.ir.passes.scalars;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFieldStorage;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrValueId;

/** Preserve storage semantics when replacing a field or array element with a register. */
@:nullSafety(Strict)
class IrStoreNormalization {
	/** An I32 constant or a nonnegative AND mask proves a bound without assuming anything about other stores. */
	public static function fitsInt(body:IrBody, value:IrValueId, storage:IrScalarStorage):Bool {
		if (storage.size != 1 && storage.size != 2)
			return false;
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		var limit = 1 << (8 * storage.size - (storage.signed ? 1 : 0));
		switch body.opcode(row) {
			case IrOpcode.ConstInt:
				var number = body.aux(row);
				return number >= (storage.signed ? -limit : 0) && number < limit;
			case IrOpcode.BitAnd:
				for (i in 0...2) {
					var mask = body.definingRow(body.resolve(body.operand(row, i)));
					if (mask >= 0 && body.opcode(mask) == IrOpcode.ConstInt && body.aux(mask) >= 0 && body.aux(mask) < limit)
						return true;
				}
			default:
		}
		return false;
	}

	public static function normalize(body:IrBody, block:Int, row:Int, value:IrValueId, declared:IrType,
			nativeLayout:Null<IrObjectFieldNativeLayout>):IrValueId {
		var provenance = body.position(row),
			native = IrFieldStorage.scalar(declared, nativeLayout),
			width = native == null ? 0 : native.size,
			type = body.valueType(value),
			bits = switch type {
				case I32: 32;
				case I64: 64;
				default: 0;
			};
		if (native != null && bits > 0 && width > 0 && width * 8 < bits) {
			if (bits == 32 && fitsInt(body, value, native))
				return value;
			var typeId = body.valueTypeId(value),
				shift = body.newValue("$sroa-shift", body.typeId(I32)),
				shifted = body.newValue("$sroa-truncate", typeId),
				result = body.newValue("$sroa-extend", typeId);
			body.beginRow();
			body.linkBefore(block, row, body.endRow(IrOpcode.ConstInt, shift, bits - width * 8, provenance));
			body.beginRow();
			body.pushOperand(value);
			body.pushOperand(shift);
			body.linkBefore(block, row, body.endRow(IrOpcode.ShiftLeft, shifted, 0, provenance));
			body.beginRow();
			body.pushOperand(shifted);
			body.pushOperand(shift);
			body.linkBefore(block, row,
				body.endRow(native.signed ? IrOpcode.ShiftRight : IrOpcode.UnsignedShiftRight, result, 0, provenance));
			return result;
		}
		switch type {
			case F32:
				var wide = body.newValue("$sroa-f64", body.typeId(F64)),
					result = body.newValue("$sroa-f32", body.typeId(F32));
				body.beginRow();
				body.pushOperand(value);
				body.linkBefore(block, row, body.endRow(IrOpcode.FloatToFloat, wide, 0, provenance));
				body.beginRow();
				body.pushOperand(wide);
				body.linkBefore(block, row, body.endRow(IrOpcode.FloatToFloat, result, 0, provenance));
				return result;
			default:
				return value;
		}
	}
}
