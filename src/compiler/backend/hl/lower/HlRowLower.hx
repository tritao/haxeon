package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.lower.HlArrayLower;
import compiler.backend.hl.lower.HlLower;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.objects.IrStructureAccess;

/** Lowers one instruction row that is not a terminator. */
@:allow(compiler.backend.hl.lower)
class HlRowLower {
	static inline function isIntZero(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstInt && body.aux(def) == 0;
	}

	static inline function isBoolFalse(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == 0;
	}

	static inline function isBoolTrue(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == 1;
	}

	static inline function isIntRegisterType(type:IrType):Bool
		return switch type {
			case I32, I64: true;
			default: false;
		};

	/** Lowers instruction row `row` of block `block`, which has opcode `opcode` and defines `output`. */
	static function lowerRow(lower:HlLower, row:Int, opcode:IrOpcode, output:IrValueId, block:Int, fusedCondition:Int,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder, uses:Array<Int>,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks, exactTypes:compiler.ir.analysis.IrExactTypeFacts,
			firstBinding:Array<Int>, arrayRecasts:Array<Int>, catchValues:Array<Int>):Void {
		var body = lower.requireBody();
		var scalarOptionals = lower.scratch.scalarLocals;
		switch opcode {
			case IrOpcode.Phi:
			case IrOpcode.ClassId:
				// The fork's `std.class_id`, which the JIT inlines as two loads and the C backend as a field read.
				instructions.emit(HlOp.Call1, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlCallLower.requireFunction(lower, HlLoweringDecisions.CLASS_ID),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.ConstVoid:
				HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
			case IrOpcode.ConstInt:
				instructions.emit(HlOp.LoadInt, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.internInt(lower, body.aux(row)));
			// HashLink's constants are 32 bits, so a wider one is its high half shifted up plus its low half, sign-extended: the high
			// half carries one more when the low half's sign bit is set.
			case IrOpcode.ConstInt64:
				var high = body.auxInt(row, 0),
					low = body.auxInt(row, 1),
					destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
				if (high == (low < 0 ? -1 : 0)) {
					// `HlOp.LoadInt` sign-extends the 32-bit immediate directly into an `I64` register.
					instructions.emit(HlOp.LoadInt, destination, HlSymbolLower.internInt(lower, low));
				} else {
					var shift = HlSymbolLower.temporaryRegister(lower, I32, registerTypes),
						lowBits = HlSymbolLower.temporaryRegister(lower, I64, registerTypes);
					instructions.emit(HlOp.LoadInt, destination,
						HlSymbolLower.internInt(lower, low < 0 ? high + 1 : high));
					instructions.emit(HlOp.LoadInt, shift, HlSymbolLower.internInt(lower, 32));
					instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
					instructions.emit(HlOp.LoadInt, lowBits, HlSymbolLower.internInt(lower, low));
					instructions.emit(HlOp.Add, destination, destination, lowBits);
				}
			case IrOpcode.ConstFloat:
				instructions.emit(HlOp.LoadFloat, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.internFloat(lower, body.float(row)));
			case IrOpcode.ConstString:
				HlIntrinsicLower.lowerStringLiteral(lower, HlSymbolLower.defineRegister(lower, output, registers,
					registerTypes), body.string(row), registerTypes,
					instructions);
			case IrOpcode.StaticDataAddress:
				// RuntimeData is a Wasm-only intrinsic. The HashLink shadow module is
				// still assembled for a Wasm compilation, but never executes this path.
				instructions.emit(HlOp.LoadInt, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.internInt(lower, 0));
			case IrOpcode.PointerOffset:
				// `ORefOffset` steps by the size of what its destination refers to, so a reference to a Bool, the one-byte type a
				// register can have, steps by bytes: one address instruction, where the VM's `bytes_offset` is a call.
				if (!HlIntrinsicLower.folded(lower, output)) {
					var address = HlSymbolLower.temporaryRegisterType(lower,
						HlSymbolLower.internReference(lower, IrType.Bool), registerTypes);
					instructions.emit(HlOp.RefOffset, address,
						HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
						HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers));
					instructions.emit(HlOp.UnsafeCast,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes), address);
				}
			case IrOpcode.MemoryLoad:
				var size = body.aux(row) >> 1,
					destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					offset = HlIntrinsicLower.memoryAddress(lower, body.operand(row, 0), instructions, registers,
						registerTypes),
					base = lower.memoryBase;
				if (size == 1)
					instructions.emit(HlOp.GetI8, destination, base, offset);
				else if (size == 2)
					instructions.emit(HlOp.GetI16, destination, base, offset);
				else
					instructions.emit(HlOp.GetMem, destination, base, offset);
				if (body.aux(row) & 1 == 1 && size < 4) {
					var shift = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
						shiftCount = HlSymbolLower.internInt(lower, size == 1 ? 24 : 16);
					instructions.emit(HlOp.LoadInt, shift, shiftCount);
					instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
					instructions.emit(HlOp.ShiftRight, destination, destination, shift);
				}
			case IrOpcode.SpanGet:
				var aux = body.aux(row), size = aux >> 1, signed = aux & 1 == 1;
				var kind = switch size {
					case 1: signed ? 2 : 1;
					case 2: signed ? 4 : 3;
					case 4, 8: 0;
					default: throw new InternalError('Unsupported span element size $size');
				};
				instructions.emit(HlOp.SpanGet,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers), kind);
			case IrOpcode.MemoryStore:
				var size = body.aux(row),
					offset = HlIntrinsicLower.memoryAddress(lower, body.operand(row, 0), instructions, registers,
						registerTypes),
					base = lower.memoryBase,
					value = body.operand(row, 1);
				if (size == 1)
					instructions.emit(HlOp.SetI8, base, offset, HlSymbolLower.requireRegister(lower, value, registers));
				else if (size == 2)
					instructions.emit(HlOp.SetI16, base, offset,
						HlSymbolLower.requireRegister(lower, value, registers));
				else
					instructions.emit(HlOp.SetMem, base, offset,
						HlSymbolLower.requireRegister(lower, value, registers));
			case IrOpcode.ConstBool:
				instructions.emit(HlOp.LoadBool, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					(body.aux(row) == 1 ? 1 : 0));
			case IrOpcode.ConstNull:
				if (HlLoweringDecisions.isEnumTag(body.valueType(output)))
					instructions.emit(HlOp.LoadInt,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.internInt(lower, HlLoweringDecisions.NULL_ENUM_TAG));
				else
					instructions.emit(HlOp.LoadNull,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes));
			case IrOpcode.TypeValue:
				HlIntrinsicLower.typeValue(lower, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					body.typeOperand(row), instructions,
					registerTypes);
			case IrOpcode.ExactTypeTest:
				// A plain object of exactly the class: its type pointer equals the class's. Null reads as `void`, a virtual as its own
				// virtual type and a boxed value as its scalar type, so none of them matches an object class.
				var actual = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes);
				instructions.emit(HlOp.GetType, actual,
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
				var expected = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers);
				if ((output:Int) == fusedCondition)
					HlControlFlowLower.setFusedComparison(lower, 2, false, false, actual, expected, false);
				else
					HlCallLower.lowerEqualityBool(lower, actual, expected, output, instructions, registers,
						registerTypes);
			case IrOpcode.NullCheck:
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck,
						HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.ToDyn:
				if (!lower.scratch.unboxedArrays.has(output) || firstBinding[output] >= 0) {
					var source = body.operand(row, 0);
					HlIntrinsicLower.emitToDyn(lower, instructions,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, source, registers), body.valueType(source), registerTypes);
				}
			case IrOpcode.IntToFloat, IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat:
				instructions.emit(HlOp.ToSFloat, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.Select:
				var dst = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
				var cond = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers);
				var whenTrue = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers);
				var whenFalse = HlSymbolLower.requireRegister(lower, body.operand(row, 2), registers);
				instructions.emit(HlOp.Select, dst, cond, whenTrue, whenFalse);
			case IrOpcode.FloatUnary:
				var dst = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
				var arg = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers);
				var op = body.aux(row);
				if (op < 0 || op > 5)
					throw new InternalError('Unsupported FloatUnary op $op');
				instructions.emit(HlOp.FloatUnary, dst, arg, op);
			case IrOpcode.RefEqual:
				var pointers = HlCallLower.identityPointers(lower, row, instructions, registers, registerTypes);
				if ((output:Int) == fusedCondition)
					HlControlFlowLower.setFusedComparison(lower, 2, false, false, pointers[0], pointers[1], false);
				else
					HlCallLower.lowerEqualityBool(lower, pointers[0], pointers[1], output, instructions, registers,
						registerTypes);
			case IrOpcode.StringLength:
				// Matches `native/runtime/bytes.c`: 0 for null, else `byte_length`.
				var str = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					header = HlSymbolLower.temporaryRegisterType(lower,
						HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes);
				if (nonNull.has(row)) {
					instructions.emit(HlOp.UnsafeCast, header, str);
					instructions.emit(HlOp.FieldGet, result, header,
						compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
				} else {
					var done = HlSymbolLower.freshLabel(lower);
					instructions.emit(HlOp.LoadInt, result, HlSymbolLower.internInt(lower, 0));
					instructions.emit(HlOp.JumpNull, str, done);
					instructions.emit(HlOp.UnsafeCast, header, str);
					instructions.emit(HlOp.FieldGet, result, header,
						compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
					instructions.emit(HlOp.Label, done);
				}
			case IrOpcode.StringByteAt:
				// Matches `native/runtime/strings.c`: 0 for null or out of range, else the UTF-8 byte.
				// When `UNCHECKED_AUX` is set, BCE proved `0 <= index < StringLength(str)` (which implies `str != null`).
				var str = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					index = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
					result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					header = HlSymbolLower.temporaryRegisterType(lower,
						HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
					bytes = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
				if (compiler.ir.passes.arrays.IrBoundsCheckElimination.unchecked(body.aux(row))) {
					instructions.emit(HlOp.UnsafeCast, header, str);
					instructions.emit(HlOp.FieldGet, bytes, header,
						compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTES_FIELD);
					instructions.emit(HlOp.GetI8, result, bytes, index);
				} else {
					var byteLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
						done = HlSymbolLower.freshLabel(lower);
					instructions.emit(HlOp.LoadInt, result, HlSymbolLower.internInt(lower, 0));
					if (!nonNull.has(row))
						instructions.emit(HlOp.JumpNull, str, done);
					instructions.emit(HlOp.UnsafeCast, header, str);
					instructions.emit(HlOp.FieldGet, byteLength, header,
						compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTE_LENGTH_FIELD);
					instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, index, byteLength, done);
					instructions.emit(HlOp.FieldGet, bytes, header,
						compiler.backend.hl.incremental.HlSymbolTable.STRING_BYTES_FIELD);
					instructions.emit(HlOp.GetI8, result, bytes, index);
					instructions.emit(HlOp.Label, done);
				}
			case IrOpcode.BitCast:
				var src = body.operand(row, 0),
					inType = body.valueType(src),
					outType = body.valueType(output);
				if (!compiler.ir.IrVerifier.isValidBitCast(inType, outType))
					throw new InternalError('Invalid BitCast from $inType to $outType');
				var nativeBitCast = switch [inType, outType] {
					case [F64, I64] | [I64, F64] | [F32, I32] | [I32, F32]: true;
					default: false;
				};
				if (nativeBitCast) {
					instructions.emit(HlOp.BitCast,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, src, registers));
				} else {
					if (compiler.ir.IrVerifier.sameType(inType,
						IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK))
						|| compiler.ir.IrVerifier.sameType(outType,
						IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)))
						throw new InternalError("HashLink callbacks belong in the reference lane");
					instructions.emit(HlOp.UnsafeCast,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, src, registers));
				}
			case IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.FloatToInt:
				instructions.emit(HlOp.ToInt, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.SafeCast:
				if (lower.fusedDynGetCasts.length > 0 && lower.fusedDynGetCasts.indexOf(row) >= 0)
					return;
				var value = body.operand(row, 0), array = arrayRecasts[output];
				if (array >= 0 && firstBinding[value] < 0)
					instructions.emit(HlOp.UnsafeCast,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, IrValueId.of(array), registers));
				else if (switch body.valueType(output) {
					// The typer proved the value of this type (`IrBuilder.provenCast`): a HashLink reference is itself as any type.
					case Obj(_), IrType.Bytes if (body.aux(row) == compiler.ir.IrBuilder.PROVEN_CAST): true;
					// A value object is copied out of its box by the checked cast, which a class test does not make unneeded.
					case Obj(nameSym):
						var name = nameSym.name();
						(exactTypes.exactType(block, value) == name
							|| exactTypes.isInstance(block, value, name)) && !HlObjectLower.isValueObject(lower, output,
							name);
					// A cast to an interface was checked before it (`IrCheckedDynamicCasts`), and its value is the object. A
					// `Dynamic` becomes a structure unchecked, as in Haxe: its accesses read it by name when it is not the record.
					case Virtual(_), Structure(_): true;
					default: false;
				})
					// A dominating class test proved the value an instance of this class, so the cast cannot fail.
					instructions.emit(HlOp.UnsafeCast,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, value, registers));
				else
					instructions.emit(HlOp.SafeCast,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, value, registers));
			case IrOpcode.BeginTry:
				var catchBlock = body.auxInt(row, 0),
					handlerValue = catchBlock < catchValues.length ? catchValues[catchBlock] : -1;
				if (handlerValue < 0)
					throw new InternalError('Try block $block has no catch value in block $catchBlock');
				instructions.emit(HlOp.Trap,
					HlSymbolLower.requireRegister(lower, IrValueId.of(handlerValue), registers), catchBlock,
					(body.auxInt(row, 2) == 1 ? 1 : 0));
			case IrOpcode.EndTry:
				var catchBlock = body.auxInt(row, 0),
					handlerValue = catchBlock < catchValues.length ? catchValues[catchBlock] : -1;
				if (handlerValue < 0)
					throw new InternalError('Try block $block ends with unknown handler block $catchBlock');
				instructions.emit(HlOp.EndTrap,
					HlSymbolLower.requireRegister(lower, IrValueId.of(handlerValue), registers),
					(body.auxInt(row, 1) == 1 ? 1 : 0));
			case IrOpcode.Catch:
			case IrOpcode.GlobalGet:
				var global = HlSymbolLower.requireGlobal(lower, body.symbol(row).name);
				instructions.emit(HlOp.GlobalGet, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					global);
			case IrOpcode.TypeDescriptor:
				var global = HlSymbolLower.requireGlobal(lower,
					compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row).name));
				instructions.emit(HlOp.GlobalGet, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					global);
			case IrOpcode.GlobalSet:
				var global = HlSymbolLower.requireGlobal(lower, body.symbol(row).name);
				instructions.emit(HlOp.GlobalSet, global,
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					leftId = body.operand(row, 0),
					rightId = body.operand(row, 1);
				if (opcode == IrOpcode.Sub && isIntZero(body, leftId) && isIntRegisterType(body.valueType(output))) {
					instructions.emit(HlOp.Neg, destination, HlSymbolLower.requireRegister(lower, rightId, registers));
				} else {
					var left = HlSymbolLower.requireRegister(lower, leftId, registers),
						right = HlSymbolLower.requireRegister(lower, rightId, registers);
					instructions.emit(switch opcode {
						case IrOpcode.Add: HlOp.Add;
						case IrOpcode.Sub: HlOp.Sub;
						case IrOpcode.Mul: HlOp.Mul;
						case IrOpcode.Div: HlOp.Div;
						case IrOpcode.Mod: HlOp.Mod;
						case IrOpcode.BitAnd: HlOp.BitAnd;
						case IrOpcode.BitXor: HlOp.BitXor;
						case IrOpcode.BitOr: HlOp.BitOr;
						case IrOpcode.ShiftLeft: HlOp.ShiftLeft;
						case IrOpcode.ShiftRight: HlOp.ShiftRight;
						default: HlOp.UnsignedShiftRight;
					}, destination, left, right);
				}
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				// a <= b unsigned is b >= a, the jump the VM has.
				var left = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					right = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers);
				if ((output:Int) == fusedCondition) {
					lower.fusedPendingFloat = false;
					if (opcode == IrOpcode.UnsignedLess) {
						lower.fusedPendingOp = HlOp.JumpUnsignedLess;
						lower.fusedPendingA = left;
						lower.fusedPendingB = right;
					} else {
						lower.fusedPendingOp = HlOp.JumpUnsignedGreaterOrEqual;
						lower.fusedPendingA = right;
						lower.fusedPendingB = left;
					}
				} else {
					var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						trueLabel = HlSymbolLower.freshLabel(lower),
						endLabel = HlSymbolLower.freshLabel(lower);
					if (opcode == IrOpcode.UnsignedLess)
						instructions.emit(HlOp.JumpUnsignedLess, left, right, trueLabel);
					else
						instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, right, left, trueLabel);
					instructions.emit(HlOp.LoadBool, destination, 0);
					instructions.emit(HlOp.Jump, endLabel);
					instructions.emit(HlOp.Label, trueLabel);
					instructions.emit(HlOp.LoadBool, destination, 1);
					instructions.emit(HlOp.Label, endLabel);
				}
			case IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					left = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					right = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers);
				instructions.emit(opcode == IrOpcode.UnsignedDiv ? HlOp.UnsignedDiv : HlOp.UnsignedMod, destination,
					left, right);
			case IrOpcode.UnsignedToFloat:
				HlIntrinsicLower.lowerUnsignedToFloat(lower, output, body.operand(row, 0), registers, registerTypes,
					instructions);
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal:
				var left = body.operand(row, 0),
					right = body.operand(row, 1),
					operation = opcode == IrOpcode.Less ? 0 : opcode == IrOpcode.LessEqual ? 1 : 2,
					leftNull = operation == 2 && lower.scratch.nullValues[left],
					rightNull = operation == 2 && lower.scratch.nullValues[right];
				if ((output:Int) == fusedCondition) {
					if (operation == 2 && body.valueType(left) == IrType.Bool
						&& (isBoolFalse(body, right) || isBoolTrue(body, right))) {
						lower.fusedPendingFloat = false;
						lower.fusedPendingOp = isBoolFalse(body, right) ? HlOp.JumpFalse : HlOp.JumpTrue;
						lower.fusedPendingA = HlSymbolLower.requireRegister(lower, left, registers);
						lower.fusedPendingB = 0;
					} else if (operation == 2 && body.valueType(right) == IrType.Bool
						&& (isBoolFalse(body, left) || isBoolTrue(body, left))) {
						lower.fusedPendingFloat = false;
						lower.fusedPendingOp = isBoolFalse(body, left) ? HlOp.JumpFalse : HlOp.JumpTrue;
						lower.fusedPendingA = HlSymbolLower.requireRegister(lower, right, registers);
						lower.fusedPendingB = 0;
					} else {
						HlControlFlowLower.setFusedComparison(lower, operation, leftNull, rightNull,
							HlSymbolLower.requireRegister(lower, left, registers),
							HlSymbolLower.requireRegister(lower, right, registers),
							operation < 2 && (HlControlFlowLower.isFloat(body.valueType(left))
							|| HlControlFlowLower.isFloat(body.valueType(right))));
					}
				} else if (operation == 2 && body.valueType(left) == IrType.Bool && isBoolFalse(body, right))
					instructions.emit(HlOp.Not, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, left, registers));
				else if (operation == 2 && body.valueType(right) == IrType.Bool && isBoolFalse(body, left))
					instructions.emit(HlOp.Not, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, right, registers));
				else
					HlControlFlowLower.lowerComparison(lower, output, left, right, operation, leftNull, rightNull,
						registers, registerTypes,
						instructions);
			case IrOpcode.Call:
				HlCallLower.lowerCall(lower, row, output, block, fusedCondition, registers, registerTypes, instructions,
					uses, nonNull,
					firstBinding);
			case IrOpcode.IteratorNew:
				var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					boxedArray = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes),
					source = body.operand(row, 0);
				HlIntrinsicLower.emitToDyn(lower, instructions, boxedArray,
					HlSymbolLower.requireRegister(lower, source, registers), body.valueType(source),
					registerTypes);
				instructions.emit(HlOp.Call1, destination, HlCallLower.requireFunction(lower, "__iterator_new"),
					boxedArray);
			case IrOpcode.IteratorHasNext:
				instructions.emit(HlOp.Call1, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlCallLower.requireFunction(lower, "__iterator_has_next"),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.IteratorNext:
				var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					nextNative = HlLoweringDecisions.iteratorNextNative(body.valueType(output));
				if ((switch (nextNative.result) {
					case IrType.Dyn: true;
					default: false;
				})) {
					var dynamicResult = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes);
					instructions.emit(HlOp.Call1, dynamicResult, HlCallLower.requireFunction(lower, nextNative.name),
						HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
					instructions.emit(HlOp.SafeCast, destination, dynamicResult);
				} else
					instructions.emit(HlOp.Call1, destination, HlCallLower.requireFunction(lower, nextNative.name),
						HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.CNativeCall:
				HlCallLower.lowerCNativeCall(lower, row, output, registers, registerTypes, instructions);
			case IrOpcode.StaticClosure:
				var closureSym = body.symbol(row);
				HlCallLower.requireFunctionValue(lower, closureSym);
				instructions.emit(HlOp.StaticClosure,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlCallLower.requireFunctionBySymbol(lower, closureSym));
			case IrOpcode.InstanceClosure:
				instructions.emit(HlOp.InstanceClosure,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlCallLower.requireFunctionBySymbol(lower, body.symbol(row)),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.CallClosure:
				var closure = body.operand(row, 0);
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck, HlSymbolLower.requireRegister(lower, closure, registers));
				if ((switch (body.valueType(closure)) {
					case IrType.Dyn: true;
					default: false;
				})) {
					var callable = HlSymbolLower.temporaryRegister(lower, IrType.Bool, registerTypes),
						error = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes),
						valid = HlSymbolLower.freshLabel(lower);
					instructions.emit(HlOp.Call1, callable, HlCallLower.requireFunction(lower, "__reflect_is_function"),
						HlSymbolLower.requireRegister(lower, closure, registers));
					instructions.emit(HlOp.JumpTrue, callable, valid);
					HlIntrinsicLower.lowerStringLiteral(lower, error, HlLoweringDecisions.CALL_ERROR, registerTypes,
						instructions);
					instructions.emit(HlOp.Throw, error);
					instructions.emit(HlOp.Label, valid);
				}
				instructions.emitPool(HlOp.CallClosure,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, closure, registers),
					HlCallLower.operandRegisters(lower, row, 1, registers));
			case IrOpcode.ExactCast:
				// The verifier requires a dominating exact-class test, so the cast cannot fail.
				instructions.emit(HlOp.UnsafeCast,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.Upcast:
				// HashLink accepts a subclass register wherever its base class is expected.
				instructions.emit(HlOp.Move, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.ToVirtual:
				// An interface value is its object, in a Dyn register (docs/design/INTERFACE_VALUES.md).
				var source = body.operand(row, 0);
				HlIntrinsicLower.emitToDyn(lower, instructions,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, source, registers), body.valueType(source), registerTypes);
			case IrOpcode.MethodCall:
				var object = body.operand(row, 0),
					objectType = body.valueType(object),
					methodName = body.symbol(row).name,
					methodArguments = HlCallLower.operandRegisters(lower, row, 0, registers),
					valueMethod = HlCallLower.valueMethodFunction(lower, objectType, object, methodName);
				if (valueMethod == null)
					valueMethod = HlCallLower.addedMethodFunction(lower, objectType, methodName);
				if (valueMethod != null) {
					// A value class has no prototype to dispatch through and cannot be subclassed, so its methods are direct calls,
					// as are methods a live patch added.
					var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						functionIndex = HlCallLower.requireFunction(lower, valueMethod);
					switch methodArguments.length {
						case 1: instructions.emit(HlOp.Call1, destination, functionIndex, methodArguments[0]);
						case 2: instructions.emit(HlOp.Call2, destination, functionIndex, methodArguments[0],
							methodArguments[1]);
						default: instructions.emitPool(HlOp.CallN, destination, functionIndex, methodArguments);
					}
				} else
					instructions.emitPool(HlOp.CallMethod,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlCallLower.requireObjectMethod(lower, objectType, object, methodName), methodArguments);
			case IrOpcode.ValueInit:
				var local = scalarOptionals.get(output);
				if (local != null) {
					for (field in local.declarations) {
						var target:Int = cast local.fields.get(field.name);
						switch IrTypeTools.valueType(field.type) {
							case Bool: instructions.emit(HlOp.LoadBool, target, 0);
							case I32, I64: instructions.emit(HlOp.LoadInt, target, HlSymbolLower.internInt(lower, 0));
							case F32,
								F64: instructions.emit(HlOp.LoadFloat, target, HlSymbolLower.internFloat(lower, 0.0));
							default: instructions.emit(HlOp.LoadNull, target);
						}
					}
				} else
					instructions.emit(HlOp.New, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlObjectLower.requireObjectType(lower,
						compiler.ir.IrTypeTools.valueObjectName(body.valueType(output)),
						body.valueSymbolId(output)), 0);
			case IrOpcode.NewObject:
				instructions.emit(HlOp.New, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlObjectLower.requireObjectType(lower, body.symbol(row).name, body.valueSymbolId(output)), 0);
			case IrOpcode.NewArray:
				var outType = body.valueType(output),
					element = switch outType {
						case Array(e): e;
						default: throw new InternalError("NewArray must return an array");
					},
						kind = compiler.ir.IrArrayNatives.kindOf(element),
						lengthReg = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
						destReg = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
				if (kind == "i8" || kind == "u8" || kind == "i16" || kind == "u16" || kind == "u32" || kind == "u64"
					|| kind == "bytes") {
					instructions.emit(HlOp.Call1, destReg, HlCallLower.requireFunction(lower, "__array_alloc_" + kind),
						lengthReg);
				} else if (kind == "ref" && !compiler.ir.IrTypeTools.isDynamic(element)
					&& HlLoweringDecisions.nestedArrayElement(element) != null) {
					var typeReg = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
						rawReg = HlSymbolLower.temporaryRegister(lower, IrType.Array(IrType.Dyn), registerTypes);
					HlIntrinsicLower.typeValue(lower, typeReg, element, instructions, registerTypes);
					instructions.emit(HlOp.Call2, rawReg, HlCallLower.requireFunction(lower, "__array_alloc_typed_ref"),
						lengthReg, typeReg);
					instructions.emit(HlOp.UnsafeCast, destReg, rawReg);
				} else {
					var elemTypeIndex = switch element {
						case Virtual(nameSym): HlSymbolLower.interfaceType(lower, nameSym.name());
						default: HlSymbolLower.internType(lower, element);
					};
					instructions.emit(HlOp.AllocArray, destReg, elemTypeIndex, lengthReg);
				}
			case IrOpcode.FieldGet:
				HlObjectLower.lowerFieldGet(lower, row, output, registers, registerTypes, instructions);
			// One instruction: the VM tests for the shape's record and reads or writes the field in place, else calls the reader or
			// writer (`IrStructureAccess`), which the early run made for this field type.
			case IrOpcode.StructureGet:
				var object = body.operand(row, 0),
					shape = HlObjectLower.structureShape(lower, object),
					field = IrStructureAccess.fieldName(body, row);
				instructions.emitStructure(HlOp.StructGet,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, object, registers),
					HlCallLower.requireFunction(lower, IrStructureAccess.helper(body, row)),
					HlObjectLower.requireObjectType(lower, shape),
					HlObjectLower.requireObjectFieldByType(lower, SymbolTable.intern(shape), shape, IrSymbol.of(field)),
					HlSymbolLower.internStringLiteral(lower, field));
			case IrOpcode.StructureSet:
				var object = body.operand(row, 0),
					shape = HlObjectLower.structureShape(lower, object),
					field = IrStructureAccess.fieldName(body, row);
				instructions.emitStructure(HlOp.StructSet, HlSymbolLower.requireRegister(lower, object, registers),
					HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
					HlCallLower.requireFunction(lower, IrStructureAccess.helper(body, row)),
					HlObjectLower.requireObjectType(lower, shape),
					HlObjectLower.requireObjectFieldByType(lower, SymbolTable.intern(shape), shape, IrSymbol.of(field)),
					HlSymbolLower.internStringLiteral(lower, field));
			case IrOpcode.FieldSet:
				var object = body.operand(row, 0),
					fieldSym = body.symbol(row),
					fieldName = fieldSym.name,
					value = body.operand(row, 1),
					local = scalarOptionals.get(object);
				if (local != null) {
					var destination:Int = cast local.fields.get(fieldName);
					instructions.emit(HlOp.Move, destination, HlSymbolLower.requireRegister(lower, value, registers));
				} else {
					var objectType = body.valueType(object),
						receiver = HlSymbolLower.requireRegister(lower, object, registers),
						field = HlObjectLower.requireObjectField(lower, objectType, object, fieldSym),
						source = HlSymbolLower.requireRegister(lower, value, registers),
						nativeLayout = HlObjectLower.objectFieldNativeLayout(lower, objectType, object, fieldName),
						nativeStorageType = HlSymbolLower.internNativeStorage(lower, body.valueType(value),
							nativeLayout);
					if (nativeStorageType != null && HlSymbolLower.narrowerThanRegister(body.valueType(value),
						nativeLayout)) {
						var storageSource = HlSymbolLower.temporaryRegisterType(lower, nativeStorageType,
							registerTypes);
						instructions.emit(HlOp.ToInt, storageSource, source);
						source = storageSource;
					}
					instructions.emit(HlOp.FieldSet, receiver, field, source);
				}
			case IrOpcode.ArrayGet:
				var array = body.operand(row, 0),
					index = body.operand(row, 1),
					destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					narrow = HlArrayLower.narrowArrayStorage(lower, body.valueType(array)),
					unchecked = IrBoundsCheckElimination.unchecked(body.aux(row))
						|| lower.arrayBounds.isProven(array, index),
					op = unchecked ? HlOp.ArrayGetUnchecked : HlOp.ArrayGet;
				if (narrow == null) {
					instructions.emit(op, destination, HlSymbolLower.requireRegister(lower, array, registers),
						HlSymbolLower.requireRegister(lower, index, registers));
				} else {
					// HashLink reads an element at the register's width: read it narrow, then extend it as its type says.
					var stored = HlSymbolLower.temporaryRegisterType(lower, narrow, registerTypes),
						element = HlArrayLower.arrayStorageElement(body.valueType(array));
					instructions.emit(op, stored, HlSymbolLower.requireRegister(lower, array, registers),
						HlSymbolLower.requireRegister(lower, index, registers));
					instructions.emit(HlOp.ToInt, destination, stored);
					if (compiler.ir.IrTypeTools.storageSigned(element)) {
						var shift = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
						instructions.emit(HlOp.LoadInt, shift,
							HlSymbolLower.internInt(lower, 32 - compiler.ir.IrTypeTools.storageBytes(element) * 8));
						instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
						instructions.emit(HlOp.ShiftRight, destination, destination, shift);
					}
				}
				lower.arrayBounds.prove(array, index);
			case IrOpcode.ArraySet:
				var array = body.operand(row, 0),
					index = body.operand(row, 1),
					value = body.operand(row, 2),
					narrow = HlArrayLower.narrowArrayStorage(lower, body.valueType(array)),
					unchecked = IrBoundsCheckElimination.unchecked(body.aux(row))
						|| lower.arrayBounds.isProven(array, index),
					op = unchecked ? HlOp.ArraySetUnchecked : HlOp.ArraySet;
				if (narrow != null) {
					// A value is in its element's range already; the write keeps its low bytes.
					var stored = HlSymbolLower.temporaryRegisterType(lower, narrow, registerTypes);
					instructions.emit(HlOp.ToInt, stored, HlSymbolLower.requireRegister(lower, value, registers));
					instructions.emit(op, HlSymbolLower.requireRegister(lower, array, registers),
						HlSymbolLower.requireRegister(lower, index, registers), stored);
				} else
					instructions.emit(op, HlSymbolLower.requireRegister(lower, array, registers),
						HlSymbolLower.requireRegister(lower, index, registers),
						HlSymbolLower.requireRegister(lower, value, registers));
				lower.arrayBounds.prove(array, index);
			case IrOpcode.ArraySize:
				instructions.emit(HlOp.ArraySize, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case IrOpcode.MakeEnum:
				var constructor = body.auxInt(row, 1), outputType = body.valueType(output);
				if (HlLoweringDecisions.isEnumTag(outputType))
					instructions.emit(HlOp.LoadInt,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.internInt(lower, constructor + HlLoweringDecisions.ENUM_TAG_BIAS));
				else {
					var typeName = body.symbol(row).name,
						destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						enumConstructor = HlObjectLower.requireEnumConstructor(lower, typeName, outputType, constructor,
							body.valueSymbolId(output)),
						args = HlCallLower.operandRegisters(lower, row, 0, registers);
					if (HlLoweringDecisions.isEnumConstant(body, row))
						HlIntrinsicLower.lowerEnumConstant(lower, destination, typeName, enumConstructor, instructions);
					else
						instructions.emitPool(HlOp.MakeEnum, destination, enumConstructor, args);
				}
			case IrOpcode.EnumIndex:
				var value = body.operand(row, 0);
				if (HlLoweringDecisions.isEnumTag(body.valueType(value))) {
					var bias = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
					instructions.emit(HlOp.LoadInt, bias,
						HlSymbolLower.internInt(lower, HlLoweringDecisions.ENUM_TAG_BIAS));
					instructions.emit(HlOp.Sub, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, value, registers), bias);
				} else
					instructions.emit(HlOp.EnumIndex,
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
						HlSymbolLower.requireRegister(lower, value, registers));
			case IrOpcode.EnumField:
				instructions.emit(HlOp.EnumField, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers), body.auxInt(row, 0),
					body.auxInt(row, 1));
			default:
				throw new InternalError('IR body row $row is not an instruction');
		}
	}
}
