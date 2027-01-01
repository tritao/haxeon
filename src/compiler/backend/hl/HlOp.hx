package compiler.backend.hl;

/**
 * Dense integer opcode tags for `HlBody` (the columnar counterpart of `HlInstruction`, distinct from
 * the wire-format `HlOpcode` table). Each instruction stores up to 4 integer fields (`a`, `b`, `c`, `d`),
 * with variadic opcodes (`CallN`, `CallClosure`, `CallMethod`, `MakeEnum`, `Switch`) and the structure accesses
 * (`StructGet`, `StructSet`) storing
 * `(poolStart, poolCount)` in `(c, d)` indexing into `HlBody.pool`.
 */
enum abstract HlOp(Int) from Int to Int {
	public static inline final Move:HlOp = 0;
	public static inline final LoadInt:HlOp = 1;
	public static inline final LoadFloat:HlOp = 2;
	public static inline final LoadString:HlOp = 3;
	public static inline final LoadBool:HlOp = 4;
	public static inline final LoadNull:HlOp = 5;
	public static inline final LoadType:HlOp = 6;
	public static inline final ToDyn:HlOp = 7;
	public static inline final GetType:HlOp = 8;
	public static inline final GetTID:HlOp = 9;
	public static inline final ToSFloat:HlOp = 10;
	public static inline final ToInt:HlOp = 11;
	public static inline final SafeCast:HlOp = 12;
	public static inline final UnsafeCast:HlOp = 13;
	public static inline final Ref:HlOp = 14;
	public static inline final StackArea:HlOp = 15;
	public static inline final Unref:HlOp = 16;
	public static inline final Setref:HlOp = 17;
	public static inline final RefOffset:HlOp = 18;
	public static inline final Trap:HlOp = 19;
	public static inline final EndTrap:HlOp = 20;
	public static inline final GlobalGet:HlOp = 21;
	public static inline final GlobalSet:HlOp = 22;
	public static inline final Add:HlOp = 23;
	public static inline final Sub:HlOp = 24;
	public static inline final Mul:HlOp = 25;
	public static inline final Div:HlOp = 26;
	public static inline final Mod:HlOp = 27;
	public static inline final BitAnd:HlOp = 28;
	public static inline final BitXor:HlOp = 29;
	public static inline final BitOr:HlOp = 30;
	public static inline final ShiftLeft:HlOp = 31;
	public static inline final ShiftRight:HlOp = 32;
	public static inline final UnsignedShiftRight:HlOp = 33;
	public static inline final UnsignedDiv:HlOp = 34;
	public static inline final UnsignedMod:HlOp = 35;
	public static inline final ToUFloat:HlOp = 36;
	public static inline final Call0:HlOp = 37;
	public static inline final Call1:HlOp = 38;
	public static inline final Call2:HlOp = 39;
	public static inline final CallN:HlOp = 40;
	public static inline final StaticClosure:HlOp = 41;
	public static inline final InstanceClosure:HlOp = 42;
	public static inline final CallClosure:HlOp = 43;
	public static inline final NullCheck:HlOp = 44;
	public static inline final CallMethod:HlOp = 46;
	public static inline final New:HlOp = 47;
	public static inline final FieldGet:HlOp = 48;
	public static inline final FieldSet:HlOp = 49;
	public static inline final ArrayGet:HlOp = 50;
	public static inline final ArraySet:HlOp = 51;
	public static inline final GetI8:HlOp = 52;
	public static inline final GetI16:HlOp = 53;
	public static inline final GetMem:HlOp = 54;
	public static inline final SetI8:HlOp = 55;
	public static inline final SetI16:HlOp = 56;
	public static inline final SetMem:HlOp = 57;
	public static inline final ArraySize:HlOp = 58;
	public static inline final RefData:HlOp = 59;
	public static inline final MakeEnum:HlOp = 60;
	public static inline final EnumIndex:HlOp = 61;
	public static inline final EnumField:HlOp = 62;
	public static inline final JumpSignedLessOrEqual:HlOp = 63;
	public static inline final JumpSignedLess:HlOp = 64;
	public static inline final JumpUnsignedLess:HlOp = 65;
	public static inline final JumpNull:HlOp = 66;
	public static inline final JumpEqual:HlOp = 67;
	public static inline final JumpTrue:HlOp = 68;
	public static inline final JumpFalse:HlOp = 69;
	public static inline final JumpSignedGreaterOrEqual:HlOp = 70;
	public static inline final JumpUnsignedGreaterOrEqual:HlOp = 71;
	public static inline final JumpSignedGreater:HlOp = 72;
	public static inline final JumpNotNull:HlOp = 73;
	public static inline final JumpNotEqual:HlOp = 74;
	public static inline final JumpNotLess:HlOp = 75;
	public static inline final JumpNotGreaterOrEqual:HlOp = 76;
	public static inline final Jump:HlOp = 77;
	public static inline final Switch:HlOp = 78;
	public static inline final Label:HlOp = 79;
	public static inline final Return:HlOp = 80;
	public static inline final Throw:HlOp = 81;
	public static inline final Rethrow:HlOp = 82;

	/** A structure field access (`HlInstruction.StructGet`/`StructSet`): its two registers in `(a, b)`, and in the pool the
	 * reader or writer, the record type, the field and the name's global. */
	public static inline final StructGet:HlOp = 83;

	public static inline final StructSet:HlOp = 84;
	public static inline final Neg:HlOp = 85;
	public static inline final Not:HlOp = 86;
	public static inline final Incr:HlOp = 87;
	public static inline final Decr:HlOp = 88;
	public static inline final DynGet:HlOp = 89;
	public static inline final ArrayGetUnchecked:HlOp = 90;
	public static inline final ArraySetUnchecked:HlOp = 91;
	public static inline final Select:HlOp = 92;
	public static inline final FloatUnary:HlOp = 93;
	public static inline final SpanGet:HlOp = 94;
	public static inline final BitCast:HlOp = 95;
	public static inline final AllocArray:HlOp = 96;

	/** Whether this opcode stores a variadic slice `(poolStart, poolCount)` in `(c, d)`. */
	public inline function hasPool():Bool
		return this == CallN || this == CallClosure || this == CallMethod || this == MakeEnum || this == Switch
			|| this == StructGet || this == StructSet;
}
