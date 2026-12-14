package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;

/** The registers an instruction names, with whether it writes them, and in-place register renaming on `HlBodyBuilder`. */
@:nullSafety(Strict)
class HlRegisters {
	/** Calls `use` with each register instruction `index` names, `written` for the one it defines. Reads come before the write. */
	public static function each(body:HlBodyBuilder, index:Int, use:(register:Int, written:Bool) -> Void):Void {
		var op:HlOp = body.opcodes[index];
		switch op {
			case HlOp.LoadInt, HlOp.LoadFloat, HlOp.LoadString, HlOp.LoadBool, HlOp.LoadNull, HlOp.LoadType,
				HlOp.StackArea, HlOp.Trap, HlOp.GlobalGet, HlOp.Call0, HlOp.StaticClosure, HlOp.New:
				use(body.a[index], true);
			case HlOp.EndTrap, HlOp.NullCheck, HlOp.JumpNull, HlOp.JumpTrue, HlOp.JumpFalse, HlOp.JumpNotNull,
				HlOp.Return, HlOp.Throw, HlOp.Rethrow, HlOp.Switch:
				use(body.a[index], false);
			case HlOp.GlobalSet:
				use(body.b[index], false);
			case HlOp.Incr, HlOp.Decr:
				use(body.a[index], false);
				use(body.a[index], true);
			case HlOp.Move, HlOp.ToDyn, HlOp.GetType, HlOp.GetTID, HlOp.ToSFloat, HlOp.ToUFloat, HlOp.ToInt,
				HlOp.SafeCast, HlOp.UnsafeCast, HlOp.Ref, HlOp.Unref, HlOp.FieldGet, HlOp.DynGet, HlOp.ArraySize,
				HlOp.RefData, HlOp.EnumIndex, HlOp.EnumField, HlOp.StructGet, HlOp.Neg, HlOp.Not:
				use(body.b[index], false);
				use(body.a[index], true);
			case HlOp.Call1, HlOp.InstanceClosure:
				use(body.c[index], false);
				use(body.a[index], true);
			case HlOp.Setref, HlOp.JumpSignedLessOrEqual, HlOp.JumpSignedLess, HlOp.JumpUnsignedLess, HlOp.JumpEqual,
				HlOp.JumpSignedGreaterOrEqual, HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpSignedGreater,
				HlOp.JumpNotEqual, HlOp.JumpNotLess, HlOp.JumpNotGreaterOrEqual, HlOp.StructSet:
				use(body.a[index], false);
				use(body.b[index], false);
			case HlOp.FieldSet:
				use(body.a[index], false);
				use(body.c[index], false);
			case HlOp.RefOffset, HlOp.Add, HlOp.Sub, HlOp.Mul, HlOp.Div, HlOp.Mod, HlOp.BitAnd, HlOp.BitXor, HlOp.BitOr,
				HlOp.ShiftLeft, HlOp.ShiftRight, HlOp.UnsignedShiftRight, HlOp.UnsignedDiv, HlOp.UnsignedMod,
				HlOp.ArrayGet, HlOp.GetI8, HlOp.GetI16, HlOp.GetMem:
				use(body.b[index], false);
				use(body.c[index], false);
				use(body.a[index], true);
			case HlOp.Call2:
				use(body.c[index], false);
				use(body.d[index], false);
				use(body.a[index], true);
			case HlOp.ArraySet, HlOp.SetI8, HlOp.SetI16, HlOp.SetMem:
				use(body.a[index], false);
				use(body.b[index], false);
				use(body.c[index], false);
			case HlOp.CallN, HlOp.CallMethod, HlOp.MakeEnum:
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					use(body.pool[start + i], false);
				use(body.a[index], true);
			case HlOp.CallClosure:
				use(body.b[index], false);
				var start = body.c[index], count = body.d[index];
				for (i in 0...count)
					use(body.pool[start + i], false);
				use(body.a[index], true);
			default:
		}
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
				HlOp.JumpNotGreaterOrEqual, HlOp.StructGet, HlOp.StructSet, HlOp.Neg, HlOp.Not:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
			case HlOp.Call1, HlOp.InstanceClosure, HlOp.FieldSet:
				body.a[index] = mapping[body.a[index]];
				body.c[index] = mapping[body.c[index]];
			case HlOp.RefOffset, HlOp.Add, HlOp.Sub, HlOp.Mul, HlOp.Div, HlOp.Mod, HlOp.BitAnd, HlOp.BitXor, HlOp.BitOr,
				HlOp.ShiftLeft, HlOp.ShiftRight, HlOp.UnsignedShiftRight, HlOp.UnsignedDiv, HlOp.UnsignedMod,
				HlOp.ArrayGet, HlOp.GetI8, HlOp.GetI16, HlOp.GetMem, HlOp.ArraySet, HlOp.SetI8, HlOp.SetI16,
				HlOp.SetMem:
				body.a[index] = mapping[body.a[index]];
				body.b[index] = mapping[body.b[index]];
				body.c[index] = mapping[body.c[index]];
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
