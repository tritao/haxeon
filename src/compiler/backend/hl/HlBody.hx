package compiler.backend.hl;

import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.core.InternalError;
import compiler.ir.IrColumn;
import compiler.ir.IrColumn.IrColumnPacker;
import std.bytes.Bytes;

/**
 * Flat, pointer-free columnar representation of a HashLink function's symbolic instructions
 * (the HashLink counterpart of `IrBody`). Opcodes are packed one byte per instruction in
 * `Bytes`, and operand fields are stored in parallel 32-bit `IrColumn` blocks (sharing an
 * empty column whenever `c`, `d`, or `pool` is all-zero/unused) so lowered functions hold
 * zero GC-scanned opcode objects.
 */
class HlBody {
	static final EMPTY_BYTES = Bytes.alloc(0);
	public static final EMPTY_COLUMN = new IrColumn();
	public static final EMPTY = new HlBody(EMPTY_BYTES, EMPTY_COLUMN, EMPTY_COLUMN, EMPTY_COLUMN, EMPTY_COLUMN,
		EMPTY_COLUMN);

	public final opcodes:Bytes;
	public final a:IrColumn;
	public final b:IrColumn;
	public final c:IrColumn;
	public final d:IrColumn;
	public final pool:IrColumn;

	public var length(get, never):Int;

	public function new(opcodes:Bytes, a:IrColumn, b:IrColumn, c:IrColumn, d:IrColumn, pool:IrColumn) {
		this.opcodes = opcodes;
		this.a = a;
		this.b = b;
		this.c = c;
		this.d = d;
		this.pool = pool;
	}

	inline function get_length():Int
		return opcodes.length;

	public inline function opcode(index:Int):HlOp
		return cast opcodes.get(index);

	public inline function argA(index:Int):Int
		return a[index];

	public inline function argB(index:Int):Int
		return b[index];

	public inline function argC(index:Int):Int
		return c.length == 0 ? 0 : c[index];

	public inline function argD(index:Int):Int
		return d.length == 0 ? 0 : d[index];

	public inline function poolStart(index:Int):Int
		return c.length == 0 ? 0 : c[index];

	public inline function poolCount(index:Int):Int
		return d.length == 0 ? 0 : d[index];

	public inline function poolAt(index:Int, offset:Int):Int
		return pool[(c.length == 0 ? 0 : c[index]) + offset];

	/** Structural equality over the flat columns. */
	public static function same(left:HlBody, right:HlBody):Bool {
		if (left == right)
			return true;
		var count = left.length;
		if (count != right.length || left.pool.length != right.pool.length || left.c.length != right.c.length
			|| left.d.length != right.d.length)
			return false;
		if (left.opcodes != right.opcodes && left.opcodes.compare(right.opcodes) != 0)
			return false;
		for (index in 0...count)
			if (left.a[index] != right.a[index] || left.b[index] != right.b[index])
				return false;
		if (left.c != right.c)
			for (index in 0...left.c.length)
				if (left.c[index] != right.c[index])
					return false;
		if (left.d != right.d)
			for (index in 0...left.d.length)
				if (left.d[index] != right.d[index])
					return false;
		if (left.pool != right.pool)
			for (index in 0...left.pool.length)
				if (left.pool[index] != right.pool[index])
					return false;
		return true;
	}

	/** Whether `op` is any control-flow jump (including `Switch` and `Trap`). */
	public static function jumpsOp(op:HlOp):Bool
		return switch op {
			case HlOp.JumpSignedLessOrEqual, HlOp.JumpSignedLess, HlOp.JumpUnsignedLess, HlOp.JumpNull, HlOp.JumpEqual,
				HlOp.JumpTrue, HlOp.JumpFalse, HlOp.JumpSignedGreaterOrEqual, HlOp.JumpUnsignedGreaterOrEqual,
				HlOp.JumpSignedGreater, HlOp.JumpNotNull, HlOp.JumpNotEqual, HlOp.JumpNotLess,
				HlOp.JumpNotGreaterOrEqual, HlOp.Jump, HlOp.Switch, HlOp.Trap: true;
			default: false;
		};

	/** The single label target of a non-switch jump or trap, or `-1` if `op` has none. */
	public static function jumpTargetOf(op:HlOp, f0:Int, f1:Int, f2:Int):Int
		return switch op {
			case HlOp.Jump: f0;
			case HlOp.JumpNull, HlOp.JumpNotNull, HlOp.JumpTrue, HlOp.JumpFalse, HlOp.Trap: f1;
			case HlOp.JumpSignedLessOrEqual, HlOp.JumpSignedLess, HlOp.JumpUnsignedLess, HlOp.JumpEqual,
				HlOp.JumpSignedGreaterOrEqual, HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpSignedGreater,
				HlOp.JumpNotEqual, HlOp.JumpNotLess, HlOp.JumpNotGreaterOrEqual: f2;
			default: -1;
		};

	/** Encodes a symbolic `Array<HlInstruction>` into a compact flat `HlBody`. */
	public static function encode(instructions:Array<HlInstruction>):HlBody {
		if (instructions.length == 0)
			return EMPTY;
		var builder = new HlBodyBuilder();
		for (instruction in instructions)
			builder.emitInstruction(instruction);
		return builder.finish();
	}

	public static inline final REF_INT = 0;
	public static inline final REF_FLOAT = 1;
	public static inline final REF_STRING = 2;
	public static inline final REF_TYPE = 3;
	public static inline final REF_GLOBAL = 4;
	public static inline final REF_FUNCTION = 5;

	/**
	 * Visits every module-table index referenced by instructions in `body` (ints, floats, strings, types, globals, functions).
	 * Single source of truth shared by `HlSectionWriter`, `HlLink`, and `HlLowerOverlay` so new opcodes cannot drift.
	 */
	public static inline function forEachTableRef(body:HlBody, visit:(kind:Int, index:Int) -> Void):Void {
		for (i in 0...body.length)
			switch body.opcode(i) {
				case HlOp.LoadInt:
					visit(REF_INT, body.argB(i));
				case HlOp.LoadFloat:
					visit(REF_FLOAT, body.argB(i));
				case HlOp.LoadString:
					visit(REF_STRING, body.argB(i));
				case HlOp.DynGet:
					visit(REF_STRING, body.argC(i));
				case HlOp.LoadType | HlOp.New | HlOp.AllocArray:
					visit(REF_TYPE, body.argB(i));
				case HlOp.GlobalGet:
					visit(REF_GLOBAL, body.argB(i));
				case HlOp.GlobalSet:
					visit(REF_GLOBAL, body.argA(i));
				case HlOp.Call0 | HlOp.Call1 | HlOp.Call2 | HlOp.CallN | HlOp.StaticClosure | HlOp.InstanceClosure:
					visit(REF_FUNCTION, body.argB(i));
				case HlOp.StructGet | HlOp.StructSet:
					var start = body.poolStart(i);
					visit(REF_FUNCTION, body.pool[start]);
					visit(REF_TYPE, body.pool[start + 1]);
					visit(REF_GLOBAL, body.pool[start + 3]);
				default:
			}
	}

	/**
	 * Remaps every module-table index referenced by instructions in `body`. When `copy` is true, returns a new `HlBody` with
	 * copied columns (copying `pool` lazily only when a pooled instruction is remapped); when `copy` is false, mutates `body`
	 * in place and returns `body`.
	 */
	public static inline function remapTableRefs(body:HlBody, copy:Bool, map:(kind:Int, index:Int) -> Int):HlBody {
		var count = body.length;
		if (count == 0)
			return copy ? EMPTY : body;
		var a = copy ? body.a.copy() : body.a,
			b = copy ? body.b.copy() : body.b,
			c = body.c,
			pool = body.pool;
		for (i in 0...count)
			switch body.opcode(i) {
				case HlOp.LoadInt:
					b[i] = map(REF_INT, b[i]);
				case HlOp.LoadFloat:
					b[i] = map(REF_FLOAT, b[i]);
				case HlOp.LoadString:
					b[i] = map(REF_STRING, b[i]);
				case HlOp.DynGet:
					if (copy && c == body.c)
						c = body.c.copy();
					c[i] = map(REF_STRING, c[i]);
				case HlOp.LoadType | HlOp.New | HlOp.AllocArray:
					b[i] = map(REF_TYPE, b[i]);
				case HlOp.GlobalGet:
					b[i] = map(REF_GLOBAL, b[i]);
				case HlOp.GlobalSet:
					a[i] = map(REF_GLOBAL, a[i]);
				case HlOp.Call0 | HlOp.Call1 | HlOp.Call2 | HlOp.CallN | HlOp.StaticClosure | HlOp.InstanceClosure:
					b[i] = map(REF_FUNCTION, b[i]);
				case HlOp.StructGet | HlOp.StructSet:
					if (copy && pool == body.pool)
						pool = body.pool.copy();
					var start = body.poolStart(i);
					pool[start] = map(REF_FUNCTION, pool[start]);
					pool[start + 1] = map(REF_TYPE, pool[start + 1]);
					pool[start + 3] = map(REF_GLOBAL, pool[start + 3]);
				default:
			}
		return copy ? new HlBody(body.opcodes, a, b, c, body.d, pool) : body;
	}

	/**
	 * The bytes `writeTo` puts down: the opcodes padded to 4 bytes after their count, then each column, `pool` last, as its length
	 * and its little-endian entries. The query store keeps a lowered function's body in this layout (`HlLoweredStore`), and a
	 * kept function holds it compressed between builds (`HlFunction.pack`).
	 */
	public function storedSize():Int
		return 4 + ((length + 3) & ~3) + 20 + (a.length + b.length + c.length + d.length + pool.length) * 4;

	/** Writes this body's stored layout (`storedSize`) into `target` from `at`, which must have room; returns where it ends. */
	public function writeTo(target:Bytes, at:Int):Int {
		var count = length, padded = (count + 3) & ~3;
		target.setInt32(at, count);
		at += 4;
		if (count > 0)
			target.blit(at, opcodes, 0, count);
		if (padded > count)
			target.fill(at + count, padded - count, 0);
		at += padded;
		inline function put(column:IrColumn):Void {
			target.setInt32(at, column.length);
			at += 4;
			if (column.length > 0) {
				column.writeTo(target, at);
				at += column.length * 4;
			}
		}
		put(a);
		put(b);
		put(c);
		put(d);
		put(pool);
		return at;
	}

	/**
	 * The body `writeTo` wrote at `at` of `source`, no further than `limit`; it ends at `at + storedSize()`. With `viewOpcodes`, the
	 * opcodes are a view of `source`, which must then outlive the body unchanged.
	 */
	public static function readFrom(source:Bytes, at:Int, limit:Int, viewOpcodes:Bool):HlBody {
		inline function count(at:Int, width:Int):Int {
			if (at + 4 > limit)
				throw new InternalError("truncated HashLink body");
			var value = source.getInt32(at);
			if (value < 0 || at + 4 + value * width > limit)
				throw new InternalError("truncated HashLink body");
			return value;
		}
		var opcodeCount = count(at, 1), padded = (opcodeCount + 3) & ~3;
		if (at + 4 + padded > limit)
			throw new InternalError("truncated HashLink body");
		var opcodes = viewOpcodes ? Bytes.view(source, at + 4,
			opcodeCount) : source.sub(at + 4, opcodeCount);
		at += 4 + padded;
		var columns:Array<IrColumn> = [];
		for (_ in 0...5) {
			var entries = count(at, 4);
			columns.push(entries == 0 ? EMPTY_COLUMN : IrColumn.ofBytes(source, at + 4, entries));
			at += 4 + entries * 4;
		}
		return opcodeCount == 0 ? EMPTY : new HlBody(opcodes, columns[0], columns[1], columns[2], columns[3],
			columns[4]);
	}

	/** Decodes the flat columns back into `Array<HlInstruction>` (for tests and diagnostics). */
	public function decode():Array<HlInstruction> {
		var result:Array<HlInstruction> = [];
		for (index in 0...length)
			result.push(decodeAt(index));
		return result;
	}

	public function decodeAt(index:Int):HlInstruction {
		var op = opcode(index), f0 = argA(index), f1 = argB(index), f2 = argC(index), f3 = argD(index);
		return switch op {
			case HlOp.Move: Move(f0, f1);
			case HlOp.LoadInt: LoadInt(f0, f1);
			case HlOp.LoadFloat: LoadFloat(f0, f1);
			case HlOp.LoadString: LoadString(f0, f1);
			case HlOp.LoadBool: LoadBool(f0, f1 != 0);
			case HlOp.LoadNull: LoadNull(f0);
			case HlOp.LoadType: LoadType(f0, f1);
			case HlOp.ToDyn: ToDyn(f0, f1);
			case HlOp.GetType: GetType(f0, f1);
			case HlOp.GetTID: GetTID(f0, f1);
			case HlOp.ToSFloat: ToSFloat(f0, f1);
			case HlOp.ToInt: ToInt(f0, f1);
			case HlOp.SafeCast: SafeCast(f0, f1);
			case HlOp.UnsafeCast: UnsafeCast(f0, f1);
			case HlOp.Ref: Ref(f0, f1);
			case HlOp.StackArea: StackArea(f0, f1);
			case HlOp.Unref: Unref(f0, f1);
			case HlOp.Setref: Setref(f0, f1);
			case HlOp.RefOffset: RefOffset(f0, f1, f2);
			case HlOp.Trap: Trap(f0, f1, f2 != 0);
			case HlOp.EndTrap: EndTrap(f0, f1 != 0);
			case HlOp.GlobalGet: GlobalGet(f0, f1);
			case HlOp.GlobalSet: GlobalSet(f0, f1);
			case HlOp.Add: Add(f0, f1, f2);
			case HlOp.Sub: Sub(f0, f1, f2);
			case HlOp.Mul: Mul(f0, f1, f2);
			case HlOp.Div: Div(f0, f1, f2);
			case HlOp.Mod: Mod(f0, f1, f2);
			case HlOp.BitAnd: BitAnd(f0, f1, f2);
			case HlOp.BitXor: BitXor(f0, f1, f2);
			case HlOp.BitOr: BitOr(f0, f1, f2);
			case HlOp.ShiftLeft: ShiftLeft(f0, f1, f2);
			case HlOp.ShiftRight: ShiftRight(f0, f1, f2);
			case HlOp.UnsignedShiftRight: UnsignedShiftRight(f0, f1, f2);
			case HlOp.UnsignedDiv: UnsignedDiv(f0, f1, f2);
			case HlOp.UnsignedMod: UnsignedMod(f0, f1, f2);
			case HlOp.ToUFloat: ToUFloat(f0, f1);
			case HlOp.Call0: Call0(f0, f1);
			case HlOp.Call1: Call1(f0, f1, f2);
			case HlOp.Call2: Call2(f0, f1, f2, f3);
			case HlOp.CallN: CallN(f0, f1, slicePool(f2, f3));
			case HlOp.StaticClosure: StaticClosure(f0, f1);
			case HlOp.InstanceClosure: InstanceClosure(f0, f1, f2);
			case HlOp.CallClosure: CallClosure(f0, f1, slicePool(f2, f3));
			case HlOp.NullCheck: NullCheck(f0);
			case HlOp.CallMethod: CallMethod(f0, f1, slicePool(f2, f3));
			case HlOp.New: New(f0, f1, f2);
			case HlOp.FieldGet: FieldGet(f0, f1, f2);
			case HlOp.DynGet: DynGet(f0, f1, f2);
			case HlOp.FieldSet: FieldSet(f0, f1, f2);
			case HlOp.ArrayGet: ArrayGet(f0, f1, f2);
			case HlOp.ArraySet: ArraySet(f0, f1, f2);
			case HlOp.ArrayGetUnchecked: ArrayGetUnchecked(f0, f1, f2);
			case HlOp.ArraySetUnchecked: ArraySetUnchecked(f0, f1, f2);
			case HlOp.Select: Select(f0, f1, f2, f3);
			case HlOp.FloatUnary: FloatUnary(f0, f1, f2);
			case HlOp.SpanGet: SpanGet(f0, f1, f2, f3);
			case HlOp.BitCast: BitCast(f0, f1);
			case HlOp.AllocArray: AllocArray(f0, f1, f2);
			case HlOp.GetI8: GetI8(f0, f1, f2);
			case HlOp.GetI16: GetI16(f0, f1, f2);
			case HlOp.GetMem: GetMem(f0, f1, f2);
			case HlOp.SetI8: SetI8(f0, f1, f2);
			case HlOp.SetI16: SetI16(f0, f1, f2);
			case HlOp.SetMem: SetMem(f0, f1, f2);
			case HlOp.ArraySize: ArraySize(f0, f1);
			case HlOp.RefData: RefData(f0, f1);
			case HlOp.MakeEnum: MakeEnum(f0, f1, slicePool(f2, f3));
			case HlOp.EnumIndex: EnumIndex(f0, f1);
			case HlOp.EnumField: EnumField(f0, f1, f2, f3);
			case HlOp.JumpSignedLessOrEqual: JumpSignedLessOrEqual(f0, f1, f2);
			case HlOp.JumpSignedLess: JumpSignedLess(f0, f1, f2);
			case HlOp.JumpUnsignedLess: JumpUnsignedLess(f0, f1, f2);
			case HlOp.JumpNull: JumpNull(f0, f1);
			case HlOp.JumpEqual: JumpEqual(f0, f1, f2);
			case HlOp.JumpTrue: JumpTrue(f0, f1);
			case HlOp.JumpFalse: JumpFalse(f0, f1);
			case HlOp.JumpSignedGreaterOrEqual: JumpSignedGreaterOrEqual(f0, f1, f2);
			case HlOp.JumpUnsignedGreaterOrEqual: JumpUnsignedGreaterOrEqual(f0, f1, f2);
			case HlOp.JumpSignedGreater: JumpSignedGreater(f0, f1, f2);
			case HlOp.JumpNotNull: JumpNotNull(f0, f1);
			case HlOp.JumpNotEqual: JumpNotEqual(f0, f1, f2);
			case HlOp.JumpNotLess: JumpNotLess(f0, f1, f2);
			case HlOp.JumpNotGreaterOrEqual: JumpNotGreaterOrEqual(f0, f1, f2);
			case HlOp.Jump: Jump(f0);
			case HlOp.Switch: Switch(f0, slicePool(f2, f3));
			case HlOp.Label: Label(f0);
			case HlOp.Return: Return(f0);
			case HlOp.Throw: Throw(f0);
			case HlOp.Rethrow: Rethrow(f0);
			case HlOp.StructGet: StructGet(f0, f1, pool[f2], pool[f2 + 1], pool[f2 + 2], pool[f2 + 3]);
			case HlOp.StructSet: StructSet(f0, f1, pool[f2], pool[f2 + 1], pool[f2 + 2], pool[f2 + 3]);
			case HlOp.Neg: Neg(f0, f1);
			case HlOp.Not: Not(f0, f1);
			case HlOp.Incr: Incr(f0);
			case HlOp.Decr: Decr(f0);
			default: throw new InternalError('Unknown HlOp $op');
		};
	}

	function slicePool(start:Int, count:Int):Array<Int> {
		var result:Array<Int> = [];
		result.resize(count);
		for (index in 0...count)
			result[index] = pool[start + index];
		return result;
	}
}

/** Reusable scratch builder for constructing `HlBody` instances without per-instruction heap allocations. */
class HlBodyBuilder {
	static final EMPTY_COLUMN = new IrColumn();

	public final opcodes = new IrColumn();
	public final a = new IrColumn();
	public final b = new IrColumn();
	public final c = new IrColumn();
	public final d = new IrColumn();
	public final pool = new IrColumn();

	public var length(get, never):Int;

	public function new() {}

	inline function get_length():Int
		return opcodes.length;

	public function reset():Void {
		opcodes.truncate(0);
		a.truncate(0);
		b.truncate(0);
		c.truncate(0);
		d.truncate(0);
		pool.truncate(0);
	}

	public inline function emit(op:HlOp, f0:Int = 0, f1:Int = 0, f2:Int = 0, f3:Int = 0):Void {
		opcodes.push(op);
		a.push(f0);
		b.push(f1);
		c.push(f2);
		d.push(f3);
	}

	public inline function copyRow(dst:Int, src:Int):Void {
		opcodes[dst] = opcodes[src];
		a[dst] = a[src];
		b[dst] = b[src];
		c[dst] = c[src];
		d[dst] = d[src];
	}

	public function truncate(newLength:Int):Void {
		opcodes.truncate(newLength);
		a.truncate(newLength);
		b.truncate(newLength);
		c.truncate(newLength);
		d.truncate(newLength);
	}

	/** Prepends every instruction of `prefix` before the instructions already in this builder. */
	public function prepend(prefix:HlBodyBuilder):Void {
		var prefixLen = prefix.length;
		if (prefixLen == 0)
			return;
		var oldLen = opcodes.length, newLen = oldLen + prefixLen;
		opcodes.resize(newLen);
		a.resize(newLen);
		b.resize(newLen);
		c.resize(newLen);
		d.resize(newLen);
		var index = oldLen;
		while (index-- > 0)
			copyRow(index + prefixLen, index);
		var poolOffset = pool.length;
		for (i in 0...prefix.pool.length)
			pool.push(prefix.pool[i]);
		for (i in 0...prefixLen) {
			var op:HlOp = prefix.opcodes[i];
			opcodes[i] = op;
			a[i] = prefix.a[i];
			b[i] = prefix.b[i];
			c[i] = op.hasPool() ? prefix.c[i] + poolOffset : prefix.c[i];
			d[i] = prefix.d[i];
		}
	}

	public function emitPool(op:HlOp, f0:Int, f1:Int, values:Array<Int>):Void {
		var start = pool.length;
		for (value in values)
			pool.push(value);
		emit(op, f0, f1, start, values.length);
	}

	/** A structure field access: `first` and `second` as `StructGet`'s or `StructSet`'s registers, the rest in the pool. */
	public function emitStructure(op:HlOp, first:Int, second:Int, accessor:Int, record:Int, field:Int, name:Int):Void {
		var start = pool.length;
		pool.push(accessor);
		pool.push(record);
		pool.push(field);
		pool.push(name);
		emit(op, first, second, start, 4);
	}

	public function emitInstruction(instruction:HlInstruction):Void {
		switch instruction {
			case Move(dst, src):
				emit(HlOp.Move, dst, src);
			case LoadInt(dst, constant):
				emit(HlOp.LoadInt, dst, constant);
			case LoadFloat(dst, constant):
				emit(HlOp.LoadFloat, dst, constant);
			case LoadString(dst, constant):
				emit(HlOp.LoadString, dst, constant);
			case LoadBool(dst, value):
				emit(HlOp.LoadBool, dst, value ? 1 : 0);
			case LoadNull(dst):
				emit(HlOp.LoadNull, dst);
			case LoadType(dst, type):
				emit(HlOp.LoadType, dst, type);
			case ToDyn(dst, src):
				emit(HlOp.ToDyn, dst, src);
			case GetType(dst, src):
				emit(HlOp.GetType, dst, src);
			case GetTID(dst, src):
				emit(HlOp.GetTID, dst, src);
			case ToSFloat(dst, src):
				emit(HlOp.ToSFloat, dst, src);
			case ToInt(dst, src):
				emit(HlOp.ToInt, dst, src);
			case SafeCast(dst, src):
				emit(HlOp.SafeCast, dst, src);
			case UnsafeCast(dst, src):
				emit(HlOp.UnsafeCast, dst, src);
			case Ref(dst, src):
				emit(HlOp.Ref, dst, src);
			case StackArea(dst, size):
				emit(HlOp.StackArea, dst, size);
			case Unref(dst, reference):
				emit(HlOp.Unref, dst, reference);
			case Setref(reference, src):
				emit(HlOp.Setref, reference, src);
			case RefOffset(dst, reference, index):
				emit(HlOp.RefOffset, dst, reference, index);
			case Trap(dst, target, preserve):
				emit(HlOp.Trap, dst, target, preserve ? 1 : 0);
			case EndTrap(dst, preserve):
				emit(HlOp.EndTrap, dst, preserve ? 1 : 0);
			case GlobalGet(dst, global):
				emit(HlOp.GlobalGet, dst, global);
			case GlobalSet(global, src):
				emit(HlOp.GlobalSet, global, src);
			case Add(dst, left, right):
				emit(HlOp.Add, dst, left, right);
			case Sub(dst, left, right):
				emit(HlOp.Sub, dst, left, right);
			case Mul(dst, left, right):
				emit(HlOp.Mul, dst, left, right);
			case Div(dst, left, right):
				emit(HlOp.Div, dst, left, right);
			case Mod(dst, left, right):
				emit(HlOp.Mod, dst, left, right);
			case BitAnd(dst, left, right):
				emit(HlOp.BitAnd, dst, left, right);
			case BitXor(dst, left, right):
				emit(HlOp.BitXor, dst, left, right);
			case BitOr(dst, left, right):
				emit(HlOp.BitOr, dst, left, right);
			case ShiftLeft(dst, left, right):
				emit(HlOp.ShiftLeft, dst, left, right);
			case ShiftRight(dst, left, right):
				emit(HlOp.ShiftRight, dst, left, right);
			case UnsignedShiftRight(dst, left, right):
				emit(HlOp.UnsignedShiftRight, dst, left, right);
			case UnsignedDiv(dst, left, right):
				emit(HlOp.UnsignedDiv, dst, left, right);
			case UnsignedMod(dst, left, right):
				emit(HlOp.UnsignedMod, dst, left, right);
			case ToUFloat(dst, src):
				emit(HlOp.ToUFloat, dst, src);
			case Call0(dst, fn):
				emit(HlOp.Call0, dst, fn);
			case Call1(dst, fn, arg):
				emit(HlOp.Call1, dst, fn, arg);
			case Call2(dst, fn, arg1, arg2):
				emit(HlOp.Call2, dst, fn, arg1, arg2);
			case CallN(dst, fn, args):
				emitPool(HlOp.CallN, dst, fn, args);
			case StaticClosure(dst, fn):
				emit(HlOp.StaticClosure, dst, fn);
			case InstanceClosure(dst, fn, receiver):
				emit(HlOp.InstanceClosure, dst, fn, receiver);
			case CallClosure(dst, closure, args):
				emitPool(HlOp.CallClosure, dst, closure, args);
			case NullCheck(reg):
				emit(HlOp.NullCheck, reg);
			case CallMethod(dst, method, args):
				emitPool(HlOp.CallMethod, dst, method, args);
			case New(dst, type, extra):
				emit(HlOp.New, dst, type, extra);
			case FieldGet(dst, obj, field):
				emit(HlOp.FieldGet, dst, obj, field);
			case DynGet(dst, obj, field):
				emit(HlOp.DynGet, dst, obj, field);
			case FieldSet(obj, field, src):
				emit(HlOp.FieldSet, obj, field, src);
			case ArrayGet(dst, arr, index):
				emit(HlOp.ArrayGet, dst, arr, index);
			case ArraySet(arr, index, src):
				emit(HlOp.ArraySet, arr, index, src);
			case ArrayGetUnchecked(dst, arr, index):
				emit(HlOp.ArrayGetUnchecked, dst, arr, index);
			case ArraySetUnchecked(arr, index, src):
				emit(HlOp.ArraySetUnchecked, arr, index, src);
			case Select(dst, cond, whenTrue, whenFalse):
				emit(HlOp.Select, dst, cond, whenTrue, whenFalse);
			case FloatUnary(dst, src, op):
				emit(HlOp.FloatUnary, dst, src, op);
			case SpanGet(dst, span, index, kind):
				emit(HlOp.SpanGet, dst, span, index, kind);
			case BitCast(dst, src):
				emit(HlOp.BitCast, dst, src);
			case AllocArray(dst, type, length):
				emit(HlOp.AllocArray, dst, type, length);
			case GetI8(dst, ptr, off):
				emit(HlOp.GetI8, dst, ptr, off);
			case GetI16(dst, ptr, off):
				emit(HlOp.GetI16, dst, ptr, off);
			case GetMem(dst, ptr, off):
				emit(HlOp.GetMem, dst, ptr, off);
			case SetI8(ptr, off, src):
				emit(HlOp.SetI8, ptr, off, src);
			case SetI16(ptr, off, src):
				emit(HlOp.SetI16, ptr, off, src);
			case SetMem(ptr, off, src):
				emit(HlOp.SetMem, ptr, off, src);
			case ArraySize(dst, arr):
				emit(HlOp.ArraySize, dst, arr);
			case RefData(dst, arr):
				emit(HlOp.RefData, dst, arr);
			case MakeEnum(dst, ctor, args):
				emitPool(HlOp.MakeEnum, dst, ctor, args);
			case EnumIndex(dst, val):
				emit(HlOp.EnumIndex, dst, val);
			case EnumField(dst, val, ctor, field):
				emit(HlOp.EnumField, dst, val, ctor, field);
			case JumpSignedLessOrEqual(left, right, target):
				emit(HlOp.JumpSignedLessOrEqual, left, right, target);
			case JumpSignedLess(left, right, target):
				emit(HlOp.JumpSignedLess, left, right, target);
			case JumpUnsignedLess(left, right, target):
				emit(HlOp.JumpUnsignedLess, left, right, target);
			case JumpNull(val, target):
				emit(HlOp.JumpNull, val, target);
			case JumpEqual(left, right, target):
				emit(HlOp.JumpEqual, left, right, target);
			case JumpTrue(cond, target):
				emit(HlOp.JumpTrue, cond, target);
			case JumpFalse(cond, target):
				emit(HlOp.JumpFalse, cond, target);
			case JumpSignedGreaterOrEqual(left, right, target):
				emit(HlOp.JumpSignedGreaterOrEqual, left, right, target);
			case JumpUnsignedGreaterOrEqual(left, right, target):
				emit(HlOp.JumpUnsignedGreaterOrEqual, left, right, target);
			case JumpSignedGreater(left, right, target):
				emit(HlOp.JumpSignedGreater, left, right, target);
			case JumpNotNull(val, target):
				emit(HlOp.JumpNotNull, val, target);
			case JumpNotEqual(left, right, target):
				emit(HlOp.JumpNotEqual, left, right, target);
			case JumpNotLess(left, right, target):
				emit(HlOp.JumpNotLess, left, right, target);
			case JumpNotGreaterOrEqual(left, right, target):
				emit(HlOp.JumpNotGreaterOrEqual, left, right, target);
			case Jump(target):
				emit(HlOp.Jump, target);
			case Switch(val, targets):
				emitPool(HlOp.Switch, val, 0, targets);
			case Label(id):
				emit(HlOp.Label, id);
			case Return(reg):
				emit(HlOp.Return, reg);
			case Throw(reg):
				emit(HlOp.Throw, reg);
			case Rethrow(reg):
				emit(HlOp.Rethrow, reg);
			case StructGet(dst, obj, reader, record, field, name):
				emitStructure(HlOp.StructGet, dst, obj, reader, record, field, name);
			case StructSet(obj, value, writer, record, field, name):
				emitStructure(HlOp.StructSet, obj, value, writer, record, field, name);
			case Neg(dst, src):
				emit(HlOp.Neg, dst, src);
			case Not(dst, src):
				emit(HlOp.Not, dst, src);
			case Incr(reg):
				emit(HlOp.Incr, reg);
			case Decr(reg):
				emit(HlOp.Decr, reg);
		}
	}

	/** Copies the built columns into an immutable `HlBody` (packing opcodes to bytes, packing operand columns into one slab, and sharing empty columns when all-zero). */
	public function finish():HlBody {
		var count = opcodes.length;
		if (count == 0)
			return HlBody.EMPTY;
		var packed = Bytes.alloc(count);
		for (i in 0...count)
			packed.set(i, opcodes[i]);
		var hasC = anyNonZero(c), hasD = anyNonZero(d), poolLen = pool.length;
		var total = a.length + b.length + (hasC ? c.length : 0) + (hasD ? d.length : 0) + poolLen;
		var packer = new IrColumnPacker(total);
		return new HlBody(packed, packer.pack(a), packer.pack(b), hasC ? packer.pack(c) : EMPTY_COLUMN,
			hasD ? packer.pack(d) : EMPTY_COLUMN, poolLen == 0 ? EMPTY_COLUMN : packer.pack(pool));
	}

	static function anyNonZero(column:IrColumn):Bool {
		for (i in 0...column.length)
			if (column[i] != 0)
				return true;
		return false;
	}
}
