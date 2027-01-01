package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.lower.HlArrayLower;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrValueId;

/** Operations lowered inline: strings, runtime types, dynamic reads, raw memory. */
@:allow(compiler.backend.hl.lower)
class HlIntrinsicLower {
	/** `destination` becomes the runtime type a native names, as a pointer, kept in a global made on first use. */
	static function runtimeTypePointer(lower:HlLower, destination:Int, native:String, instructions:HlBodyBuilder,
			registerTypes:Array<Int>):Void {
		var type = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
			global = HlSymbolLower.internGlobalSlot(lower, native, IrType.TypeRef),
			ready = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.GlobalGet, type, global);
		instructions.emit(HlOp.JumpNotNull, type, ready);
		instructions.emit(HlOp.Call0, type, HlCallLower.requireFunction(lower, native));
		instructions.emit(HlOp.GlobalSet, global, type);
		instructions.emit(HlOp.Label, ready);
		instructions.emit(HlOp.UnsafeCast, destination, type);
	}

	/**
	 * Loads into `destination` the runtime type `type` names as a value. Storage of arrays records their element type (ADR
	 * 0034), so the type of an array of arrays is the runtime's descriptor for it, asked for once and kept in a global.
	 */
	static function typeValue(lower:HlLower, destination:Int, type:IrType, instructions:HlBodyBuilder,
			registerTypes:Array<Int>):Void {
		var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
		if (sizedNative != null) {
			runtimeTypePointer(lower, destination, sizedNative, instructions, registerTypes);
			return;
		}
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		if (nested == null) {
			instructions.emit(HlOp.LoadType, destination, switch type {
				case Virtual(nameSym): HlSymbolLower.interfaceType(lower, nameSym.name());
				default: HlSymbolLower.internType(lower, type);
			});
			return;
		}
		var cached = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
			global = HlSymbolLower.internGlobalSlot(lower,
				HlLoweringDecisions.ARRAY_TYPE_OF + ":" + IrTypeIdentity.text(nested),
				IrType.TypeRef),
			ready = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.GlobalGet, cached, global);
		instructions.emit(HlOp.JumpNotNull, cached, ready);
		var element = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes);
		typeValue(lower, element, nested, instructions, registerTypes);
		instructions.emit(HlOp.Call1, cached, HlCallLower.requireFunction(lower, HlLoweringDecisions.ARRAY_TYPE_OF),
			element);
		instructions.emit(HlOp.GlobalSet, global, cached);
		instructions.emit(HlOp.Label, ready);
		instructions.emit(HlOp.UnsafeCast, destination, cached);
	}

	static function isAscii(text:String):Bool {
		var bytes = text.utf8Bytes();
		for (index in 0...bytes.length)
			if (bytes.get(index) >= 0x80)
				return false;
		return true;
	}

	/** Whether `type` is a scalar whose `SafeCast` from `Dyn` matches typed `ODynGet` (`hl_dyn_geti`/`hl_dyn_getd`). */
	static function isFusedDynGetScalar(type:IrType):Bool
		return switch type {
			case I32, F64, Bool: true;
			default: false;
		};

	/** Whether `opcode` is pure and non-throwing, so a following scalar `SafeCast` may fuse across it into `ODynGet`. */
	static function isPureForDynGetFusion(opcode:IrOpcode):Bool
		return switch opcode {
			case IrOpcode.ConstInt, IrOpcode.ConstFloat, IrOpcode.ConstBool, IrOpcode.ConstString, IrOpcode.ConstNull,
				IrOpcode.ConstVoid, IrOpcode.TypeValue, IrOpcode.TypeDescriptor, IrOpcode.Add, IrOpcode.Sub,
				IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft,
				IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal,
				IrOpcode.IntToFloat, IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat, IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt, IrOpcode.FloatToInt, IrOpcode.Upcast, IrOpcode.RefEqual, IrOpcode.BitCast,
				IrOpcode.StringLength, IrOpcode.StringByteAt: true;
			default: false;
		};

	/**
	 * When `output` of a constant-name `__reflect_field` row has a single use (`uses[output] == 1`) and no debug binding,
	 * finds its consuming scalar `SafeCast` (`I32`/`F64`/`Bool`) either later in the same block (across pure rows) or as
	 * the first row of a uniquely-entered `Jump` target block, so `ODynGet` writes directly into the typed register.
	 */
	static function findFusedDynGetCast(lower:HlLower, body:IrBody, blockId:Int, row:Int, output:IrValueId,
			uses:Array<Int>,
			firstBinding:Array<Int>):Int {
		if (!output.exists() || uses[output] != 1 || firstBinding[output] >= 0)
			return -1;
		var scan = body.nextRow(row);
		while (scan >= 0) {
			var op = body.opcode(scan);
			if (op == IrOpcode.SafeCast && body.operand(scan, 0) == output)
				return isFusedDynGetScalar(body.valueType(body.output(scan))) ? scan : -1;
			if (op == IrOpcode.Jump) {
				var targetId = body.aux(scan), graph = lower.scratch.graph;
				if (targetId != blockId && targetId != body.blockId(0) && graph.contains(targetId)
					&& graph.predecessorCount(targetId) == 1) {
					var first = body.firstRow(graph.indexOf(targetId));
					if (first >= 0 && body.opcode(first) == IrOpcode.SafeCast && body.operand(first, 0) == output
						&& isFusedDynGetScalar(body.valueType(body.output(first))))
						return first;
				}
				return -1;
			}
			if (!isPureForDynGetFusion(op))
				return -1;
			scan = body.nextRow(scan);
		}
		return -1;
	}

	/**
	 * An `I32` or `I64` read as unsigned, as a Float. The VM's unsigned conversion reads only an `I32` as unsigned, so an `I64`
	 * converts its two halves, each exactly, and adds them: one rounding, as a native unsigned conversion makes.
	 */
	static function lowerUnsignedToFloat(lower:HlLower, output:IrValueId, value:IrValueId, registers:Array<Int>,
			registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = lower.requireBody(), source = HlSymbolLower.requireRegister(lower, value, registers);
		if (!body.valueType(value).match(I64)) {
			instructions.emit(HlOp.ToUFloat, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
				source);
			return;
		}
		var count = HlSymbolLower.temporaryRegister(lower, IrType.I64, registerTypes),
			highWide = HlSymbolLower.temporaryRegister(lower, IrType.I64, registerTypes),
			high = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			low = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			highFloat = HlSymbolLower.temporaryRegister(lower, IrType.F64, registerTypes),
			lowFloat = HlSymbolLower.temporaryRegister(lower, IrType.F64, registerTypes),
			scale = HlSymbolLower.temporaryRegister(lower, IrType.F64, registerTypes);
		instructions.emit(HlOp.LoadInt, count, HlSymbolLower.internInt(lower, 32));
		instructions.emit(HlOp.UnsignedShiftRight, highWide, source, count);
		instructions.emit(HlOp.ToInt, high, highWide);
		instructions.emit(HlOp.ToInt, low, source);
		instructions.emit(HlOp.ToUFloat, highFloat, high);
		instructions.emit(HlOp.ToUFloat, lowFloat, low);
		instructions.emit(HlOp.LoadFloat, scale, HlSymbolLower.internFloat(lower, 4294967296.0));
		instructions.emit(HlOp.Mul, highFloat, highFloat, scale);
		instructions.emit(HlOp.Add, HlSymbolLower.defineRegister(lower, output, registers, registerTypes), highFloat,
			lowFloat);
	}

	/**
	 * The pointer offsets of `fn` read only as the address of loads and stores, by output id. HashLink's memory opcodes take a
	 * byte offset register, so such an address is never made: each access takes the offset's pointer and byte offset itself.
	 * `uses` counts every read of a value; a debug binding keeps the offset, so a debugger can show it.
	 */
	static function foldPointerOffsets(lower:HlLower, uses:Array<Int>):Void {
		var body = lower.requireBody();
		var limit = body.valueLimit(),
			pointers = compiler.ir.IrPassScratch.filledInts(lower.scratch.foldedPointers, limit, -1),
			offsets = compiler.ir.IrPassScratch.filledInts(lower.scratch.foldedOffsets, limit, -1),
			addressUses = compiler.ir.IrPassScratch.filledInts(lower.scratch.addressUses, limit, 0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.PointerOffset:
						pointers[body.output(row)] = body.operand(row, 0);
						offsets[body.output(row)] = body.operand(row, 1);
					case IrOpcode.MemoryLoad, IrOpcode.MemoryStore:
						addressUses[body.operand(row, 0)]++;
					default:
				}
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			if (!body.isInlineBinding(index))
				pointers[body.bindingValue(index)] = -1;
		var any = false;
		for (id in 0...limit)
			if (pointers[id] >= 0) {
				if (addressUses[id] == 0 || addressUses[id] != uses[id])
					pointers[id] = -1;
				else
					any = true;
			}
		lower.hasFoldedAddresses = any;
	}

	/** Whether pointer offset `value` is folded into the loads and stores that read it (`foldPointerOffsets`). */
	static inline function folded(lower:HlLower, value:IrValueId):Bool
		return lower.hasFoldedAddresses && lower.scratch.foldedPointers[value] >= 0;

	/**
	 * The byte offset register of the address `pointer` for a memory access, with its base register in `memoryBase`: a folded
	 * offset's pointer and byte offset, or `pointer` itself at a zero offset.
	 */
	static function memoryAddress(lower:HlLower, pointer:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Int {
		if (folded(lower, pointer)) {
			lower.memoryBase = HlSymbolLower.requireRegister(lower, IrValueId.of(lower.scratch.foldedPointers[pointer]),
				registers);
			return HlSymbolLower.requireRegister(lower, IrValueId.of(lower.scratch.foldedOffsets[pointer]), registers);
		}
		var zeroOffset = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.LoadInt, zeroOffset, HlSymbolLower.internInt(lower, 0));
		lower.memoryBase = HlSymbolLower.requireRegister(lower, pointer, registers);
		return zeroOffset;
	}

	/**
	 * A HashLink String is an object carrying its UTF-16 data and length. A literal reads a global holding one String
	 * created when the module loads, or, for a literal a patch introduces, when the patch is applied; evaluating it
	 * allocates nothing.
	 */
	static function lowerStringLiteral(lower:HlLower, destination:Int, value:String, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void
		instructions.emit(HlOp.GlobalGet, destination, HlSymbolLower.internStringLiteral(lower, value));

	/**
	 * A constructor without fields denotes one value, so it is made the first time it is evaluated and kept in a global;
	 * every later evaluation is a global load. Making it on first use needs no initialization order, and a global a patch
	 * adds simply starts out null.
	 */
	static function lowerEnumConstant(lower:HlLower, destination:Int, typeName:String, constructor:Int,
			instructions:HlBodyBuilder):Void {
		var global = HlSymbolLower.internEnumValue(lower, typeName, constructor),
			make = HlSymbolLower.freshLabel(lower),
			done = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.GlobalGet, destination, global);
		instructions.emit(HlOp.JumpNull, destination, make);
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, make);
		instructions.emit(HlOp.MakeEnum, destination, constructor, instructions.pool.length, 0);
		instructions.emit(HlOp.GlobalSet, global, destination);
		instructions.emit(HlOp.Label, done);
	}

	/**
	 * Lowers a conversion from `sourceReg` (whose IR type is `sourceType`) to a `Dynamic` register `dstReg`.
	 * HashLink's JIT (`jit_emit.c`) lowers `OToDyn` on already-dynamic types (`hl_is_dynamic`) to a bare
	 * `STORE(dst, LOAD(src))` without emitting an `einstr`, leaving `current_block->start_pos == emit_pos - 1`; if that
	 * block then falls through to a forward-jump arrival point or `OLabel`, `split_block` refuses to split and merges
	 * predecessors directly into it, letting the `OToDyn` write clobber `dst` across every incoming edge. Emit `Move`
	 * (same `Dyn` register type) or `UnsafeCast` (other dynamic pointer types) instead, both of which emit a `MOV`
	 * `einstr` (coalesced by `jit_regs.c` when unneeded), while keeping `ToDyn` for types that require boxing.
	 */
	static function emitToDyn(lower:HlLower, target:HlBodyBuilder, dstReg:Int, sourceReg:Int, sourceType:IrType,
			registerTypes:Array<Int>):Void {
		if (isDynamicHlSource(lower, sourceType)) {
			if (registerTypes[dstReg] == registerTypes[sourceReg])
				target.emit(HlOp.Move, dstReg, sourceReg);
			else
				target.emit(HlOp.UnsafeCast, dstReg, sourceReg);
		} else
			target.emit(HlOp.ToDyn, dstReg, sourceReg);
	}

	static function isDynamicHlSource(lower:HlLower, type:IrType):Bool
		return switch type {
			case Dyn, SharedRef, Virtual(_), Structure(_), Bytes, Array(_), Enum(_), Function(_, _), Nullable(_):
				true;
			case Obj(nameSym):
				var descriptor = lower.view.shapeById(nameSym);
				descriptor == null || !descriptor.isValue;
			default:
				false;
		};

	/** The string literal defining `value`, or null. */
	static inline function constStringOf(lower:HlLower, body:IrBody, value:IrValueId):Null<String> {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstString ? body.string(def) : null;
	}

	/**
	 * Lowers `__string_equal` producing a `Bool` register: specializes against `ConstString` operands (skipping their
	 * null checks and loading their compile-time UTF-8 byte length as an immediate, with a zero-call fast path for `""`)
	 * and skips operand null checks when `IrNonNullFacts` proved both operands non-null.
	 */
	static function lowerStringEqual(lower:HlLower, row:Int, output:IrValueId, functionName:String,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks):Void {
		var body = lower.requireBody(),
			leftVal = body.operand(row, 0),
			rightVal = body.operand(row, 1),
			leftConst = constStringOf(lower, body, leftVal),
			rightConst = constStringOf(lower, body, rightVal),
			result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		if (leftConst != null && rightConst != null) {
			instructions.emit(HlOp.LoadBool, result, leftConst == rightConst ? 1 : 0);
			return;
		}
		var left = HlSymbolLower.requireRegister(lower, leftVal, registers),
			right = HlSymbolLower.requireRegister(lower, rightVal, registers),
			bothNonNull = nonNull.has(row);
		if (leftConst != null || rightConst != null) {
			var literal:String = leftConst != null ? leftConst : (rightConst != null ? rightConst : ""),
				varReg = leftConst != null ? right : left,
				byteLen = compiler.backend.hl.incremental.HlSymbolTable.utf8ByteLength(literal),
				varHeader = HlSymbolLower.temporaryRegisterType(lower,
					HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
				varLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
				done = HlSymbolLower.freshLabel(lower);
			if (byteLen == 0) {
				instructions.emit(HlOp.LoadBool, result, 0);
				if (!bothNonNull)
					instructions.emit(HlOp.JumpNull, varReg, done);
				instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
				instructions.emit(HlOp.FieldGet, varLength, varHeader,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				instructions.emit(HlOp.JumpNotEqual, varLength,
					HlArrayLower.constantRegister(lower, 0, instructions, registerTypes), done);
				instructions.emit(HlOp.LoadBool, result, 1);
				instructions.emit(HlOp.Label, done);
				return;
			}
			var pointers = HlCallLower.identityPointers(lower, row, instructions, registers, registerTypes);
			instructions.emit(HlOp.LoadBool, result, 1);
			instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], done);
			instructions.emit(HlOp.LoadBool, result, 0);
			if (!bothNonNull)
				instructions.emit(HlOp.JumpNull, varReg, done);
			instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
			instructions.emit(HlOp.FieldGet, varLength, varHeader,
				compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
			instructions.emit(HlOp.JumpNotEqual, varLength,
				HlArrayLower.constantRegister(lower, byteLen, instructions, registerTypes),
				done);
			instructions.emit(HlOp.Call2, result, HlCallLower.requireFunction(lower, functionName), left, right);
			instructions.emit(HlOp.Label, done);
			return;
		}
		var pointers = HlCallLower.identityPointers(lower, row, instructions, registers, registerTypes),
			leftHeader = HlSymbolLower.temporaryRegisterType(lower,
				HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
			rightHeader = HlSymbolLower.temporaryRegisterType(lower,
				HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
			leftLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			rightLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			done = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.LoadBool, result, 1);
		instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], done);
		instructions.emit(HlOp.LoadBool, result, 0);
		if (!bothNonNull) {
			instructions.emit(HlOp.JumpNull, left, done);
			instructions.emit(HlOp.JumpNull, right, done);
		}
		instructions.emit(HlOp.UnsafeCast, leftHeader, left);
		instructions.emit(HlOp.UnsafeCast, rightHeader, right);
		instructions.emit(HlOp.FieldGet, leftLength, leftHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.FieldGet, rightLength, rightHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.JumpNotEqual, leftLength, rightLength, done);
		instructions.emit(HlOp.Call2, result, HlCallLower.requireFunction(lower, functionName), left, right);
		instructions.emit(HlOp.Label, done);
	}

	/**
	 * Lowers `__string_equal` fused directly into a `Branch(cond, yes, no)` terminator (`yes != no`), jumping straight
	 * to `yes`/`no` without materializing intermediate `LoadBool` values or a merge label.
	 */
	static function lowerStringEqualBranch(lower:HlLower, row:Int, yes:Int, no:Int, fallsThroughTo:Int,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks):Void {
		var body = lower.requireBody(),
			functionName = body.symbol(row).name,
			leftVal = body.operand(row, 0),
			rightVal = body.operand(row, 1),
			leftConst = constStringOf(lower, body, leftVal),
			rightConst = constStringOf(lower, body, rightVal);
		if (leftConst != null && rightConst != null) {
			// Keep both branch edges live in HL bytecode: emitting an unconditional Jump (or fall-through) here
			// would strand the untaken IR successor as unreachable bytecode without an arrival point, which
			// HashLink's SSA JIT merges into the preceding block and corrupts its register state.
			var result = HlSymbolLower.defineRegister(lower, body.output(row), registers, registerTypes);
			instructions.emit(HlOp.LoadBool, result, leftConst == rightConst ? 1 : 0);
			if (yes == fallsThroughTo) {
				instructions.emit(HlOp.JumpFalse, result, no);
			} else {
				instructions.emit(HlOp.JumpTrue, result, yes);
				if (no != fallsThroughTo)
					instructions.emit(HlOp.Jump, no);
			}
			return;
		}
		var left = HlSymbolLower.requireRegister(lower, leftVal, registers),
			right = HlSymbolLower.requireRegister(lower, rightVal, registers),
			bothNonNull = nonNull.has(row);
		if (leftConst != null || rightConst != null) {
			var literal:String = leftConst != null ? leftConst : (rightConst != null ? rightConst : ""),
				varReg = leftConst != null ? right : left,
				byteLen = compiler.backend.hl.incremental.HlSymbolTable.utf8ByteLength(literal),
				varHeader = HlSymbolLower.temporaryRegisterType(lower,
					HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
				varLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			if (byteLen == 0) {
				if (!bothNonNull)
					instructions.emit(HlOp.JumpNull, varReg, no);
				instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
				instructions.emit(HlOp.FieldGet, varLength, varHeader,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				var zero = HlArrayLower.constantRegister(lower, 0, instructions, registerTypes);
				if (yes == fallsThroughTo) {
					instructions.emit(HlOp.JumpNotEqual, varLength, zero, no);
				} else {
					instructions.emit(HlOp.JumpEqual, varLength, zero, yes);
					if (no != fallsThroughTo)
						instructions.emit(HlOp.Jump, no);
				}
				return;
			}
			var pointers = HlCallLower.identityPointers(lower, row, instructions, registers, registerTypes),
				result = HlSymbolLower.defineRegister(lower, body.output(row), registers, registerTypes);
			instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], yes);
			if (!bothNonNull)
				instructions.emit(HlOp.JumpNull, varReg, no);
			instructions.emit(HlOp.UnsafeCast, varHeader, varReg);
			instructions.emit(HlOp.FieldGet, varLength, varHeader,
				compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
			instructions.emit(HlOp.JumpNotEqual, varLength,
				HlArrayLower.constantRegister(lower, byteLen, instructions, registerTypes), no);
			instructions.emit(HlOp.Call2, result, HlCallLower.requireFunction(lower, functionName), left, right);
			if (yes == fallsThroughTo) {
				instructions.emit(HlOp.JumpFalse, result, no);
			} else {
				instructions.emit(HlOp.JumpTrue, result, yes);
				if (no != fallsThroughTo)
					instructions.emit(HlOp.Jump, no);
			}
			return;
		}
		var pointers = HlCallLower.identityPointers(lower, row, instructions, registers, registerTypes),
			leftHeader = HlSymbolLower.temporaryRegisterType(lower,
				HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
			rightHeader = HlSymbolLower.temporaryRegisterType(lower,
				HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
			leftLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			rightLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			result = HlSymbolLower.defineRegister(lower, body.output(row), registers, registerTypes);
		instructions.emit(HlOp.JumpEqual, pointers[0], pointers[1], yes);
		if (!bothNonNull) {
			instructions.emit(HlOp.JumpNull, left, no);
			instructions.emit(HlOp.JumpNull, right, no);
		}
		instructions.emit(HlOp.UnsafeCast, leftHeader, left);
		instructions.emit(HlOp.UnsafeCast, rightHeader, right);
		instructions.emit(HlOp.FieldGet, leftLength, leftHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.FieldGet, rightLength, rightHeader,
			compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
		instructions.emit(HlOp.JumpNotEqual, leftLength, rightLength, no);
		instructions.emit(HlOp.Call2, result, HlCallLower.requireFunction(lower, functionName), left, right);
		if (yes == fallsThroughTo) {
			instructions.emit(HlOp.JumpFalse, result, no);
		} else {
			instructions.emit(HlOp.JumpTrue, result, yes);
			if (no != fallsThroughTo)
				instructions.emit(HlOp.Jump, no);
		}
	}
}
