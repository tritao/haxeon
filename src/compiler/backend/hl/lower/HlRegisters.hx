package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;

/** The registers an instruction names, with whether it writes them, and in-place register renaming on `HlBodyBuilder`. */
class HlRegisters {
	/**
	 * Puts the registers instruction `index` reads into `reads`, emptied first, and returns the one it writes, or -1. An
	 * instruction reads before it writes.
	 */
	public static function operands(body:HlBodyBuilder, index:Int, reads:Array<Int>):Int {
		reads.truncate(0);
		var op:HlOp = body.opcodes[index];
		switch op {
			case HlOp.LoadInt, HlOp.LoadFloat, HlOp.LoadString, HlOp.LoadBool, HlOp.LoadNull, HlOp.LoadType,
				HlOp.StackArea, HlOp.Trap, HlOp.GlobalGet, HlOp.Call0, HlOp.StaticClosure, HlOp.New:
				return body.a[index];
			case HlOp.EndTrap, HlOp.NullCheck, HlOp.JumpNull, HlOp.JumpTrue, HlOp.JumpFalse, HlOp.JumpNotNull,
				HlOp.Return, HlOp.Throw, HlOp.Rethrow, HlOp.Switch:
				reads.push(body.a[index]);
			case HlOp.GlobalSet:
				reads.push(body.b[index]);
			case HlOp.Incr, HlOp.Decr:
				reads.push(body.a[index]);
				return body.a[index];
			case HlOp.Move, HlOp.ToDyn, HlOp.GetType, HlOp.GetTID, HlOp.ToSFloat, HlOp.ToUFloat, HlOp.ToInt,
				HlOp.SafeCast, HlOp.UnsafeCast, HlOp.Ref, HlOp.Unref, HlOp.FieldGet, HlOp.DynGet, HlOp.ArraySize,
				HlOp.RefData, HlOp.EnumIndex, HlOp.EnumField, HlOp.StructGet, HlOp.Neg, HlOp.Not, HlOp.FloatUnary,
				HlOp.BitCast:
				reads.push(body.b[index]);
				return body.a[index];
			case HlOp.Call1, HlOp.InstanceClosure, HlOp.AllocArray:
				reads.push(body.c[index]);
				return body.a[index];
			case HlOp.Setref, HlOp.JumpSignedLessOrEqual, HlOp.JumpSignedLess, HlOp.JumpUnsignedLess, HlOp.JumpEqual,
				HlOp.JumpSignedGreaterOrEqual, HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpSignedGreater,
				HlOp.JumpNotEqual, HlOp.JumpNotLess, HlOp.JumpNotGreaterOrEqual, HlOp.StructSet:
				reads.push(body.a[index]);
				reads.push(body.b[index]);
			case HlOp.FieldSet:
				reads.push(body.a[index]);
				reads.push(body.c[index]);
			case HlOp.RefOffset, HlOp.Add, HlOp.Sub, HlOp.Mul, HlOp.Div, HlOp.Mod, HlOp.BitAnd, HlOp.BitXor, HlOp.BitOr,
				HlOp.ShiftLeft, HlOp.ShiftRight, HlOp.UnsignedShiftRight, HlOp.UnsignedDiv, HlOp.UnsignedMod,
				HlOp.ArrayGet, HlOp.ArrayGetUnchecked, HlOp.GetI8, HlOp.GetI16, HlOp.GetMem, HlOp.SpanGet:
				reads.push(body.b[index]);
				reads.push(body.c[index]);
				return body.a[index];
			case HlOp.Select:
				reads.push(body.b[index]);
				reads.push(body.c[index]);
				reads.push(body.d[index]);
				return body.a[index];
			case HlOp.Call2:
				reads.push(body.c[index]);
				reads.push(body.d[index]);
				return body.a[index];
			case HlOp.ArraySet, HlOp.ArraySetUnchecked, HlOp.SetI8, HlOp.SetI16, HlOp.SetMem:
				reads.push(body.a[index]);
				reads.push(body.b[index]);
				reads.push(body.c[index]);
			case HlOp.CallN, HlOp.CallMethod, HlOp.MakeEnum:
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					reads.push(body.pool[start + i]);
				return body.a[index];
			case HlOp.CallClosure:
				reads.push(body.b[index]);
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					reads.push(body.pool[start + i]);
				return body.a[index];
			default:
		}
		return -1;
	}

	/** Renames every register in instruction `index` in place via `mapping`, without allocating. */
	public static function renameInPlace(body:HlBodyBuilder, index:Int, mapping:Array<Int>):Void {
		var op:HlOp = body.opcodes[index];
		switch op {
			case HlOp.LoadInt, HlOp.LoadFloat, HlOp.LoadString, HlOp.LoadBool, HlOp.LoadNull, HlOp.LoadType,
				HlOp.StackArea, HlOp.Trap, HlOp.GlobalGet, HlOp.Call0, HlOp.StaticClosure, HlOp.New, HlOp.EndTrap,
				HlOp.NullCheck, HlOp.JumpNull, HlOp.JumpTrue, HlOp.JumpFalse, HlOp.JumpNotNull, HlOp.Return, HlOp.Throw,
				HlOp.Rethrow, HlOp.Switch, HlOp.Incr, HlOp.Decr:
				body.a[index] = mapping[body.a[index]];
			case HlOp.GlobalSet:
				body.b[index] = mapping[body.b[index]];
			case HlOp.Move, HlOp.ToDyn, HlOp.GetType, HlOp.GetTID, HlOp.ToSFloat, HlOp.ToUFloat, HlOp.ToInt,
				HlOp.SafeCast, HlOp.UnsafeCast, HlOp.Ref, HlOp.Unref, HlOp.FieldGet, HlOp.DynGet, HlOp.ArraySize,
				HlOp.RefData, HlOp.EnumIndex, HlOp.EnumField, HlOp.Setref, HlOp.JumpSignedLessOrEqual,
				HlOp.JumpSignedLess, HlOp.JumpUnsignedLess, HlOp.JumpEqual, HlOp.JumpSignedGreaterOrEqual,
				HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpSignedGreater, HlOp.JumpNotEqual, HlOp.JumpNotLess,
				HlOp.JumpNotGreaterOrEqual, HlOp.StructGet, HlOp.StructSet, HlOp.Neg, HlOp.Not, HlOp.FloatUnary,
				HlOp.BitCast:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
			case HlOp.Call1, HlOp.InstanceClosure, HlOp.FieldSet, HlOp.AllocArray:
				body.a[index] = mapping[body.a[index]];
				body.c[index] = mapping[body.c[index]];
			case HlOp.RefOffset, HlOp.Add, HlOp.Sub, HlOp.Mul, HlOp.Div, HlOp.Mod, HlOp.BitAnd, HlOp.BitXor, HlOp.BitOr,
				HlOp.ShiftLeft, HlOp.ShiftRight, HlOp.UnsignedShiftRight, HlOp.UnsignedDiv, HlOp.UnsignedMod,
				HlOp.ArrayGet, HlOp.ArrayGetUnchecked, HlOp.GetI8, HlOp.GetI16, HlOp.GetMem, HlOp.ArraySet,
				HlOp.ArraySetUnchecked, HlOp.SetI8, HlOp.SetI16, HlOp.SetMem, HlOp.SpanGet:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
				body.c[index] = mapping[body.c[index]];
			case HlOp.Select:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
				body.c[index] = mapping[body.c[index]];
				body.d[index] = mapping[body.d[index]];
			case HlOp.Call2:
				body.a[index] = mapping[body.a[index]];
				body.c[index] = mapping[body.c[index]];
				body.d[index] = mapping[body.d[index]];
			case HlOp.CallN, HlOp.CallMethod, HlOp.MakeEnum:
				body.a[index] = mapping[body.a[index]];
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					body.pool[start + i] = mapping[body.pool[start + i]];
			case HlOp.CallClosure:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					body.pool[start + i] = mapping[body.pool[start + i]];
			default:
		}
	}
}
