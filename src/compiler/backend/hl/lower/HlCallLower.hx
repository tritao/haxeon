package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.backend.hl.lower.HlArrayLower;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlLoweringDecisions.CValueCode;
import compiler.backend.hl.lower.HlLoweringDecisions.DirectCNative;
import compiler.backend.hl.lower.HlLoweringDecisions.HlCallKind;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrType;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import runtime.ValueText;

/** Direct, closure, method, interface and C native calls, and the functions they name. */
@:allow(compiler.backend.hl.lower)
class HlCallLower {
	/** The registers of operands `from` on of `row`, in order (returned in `operandRegisterScratch`). */
	static function operandRegisters(lower:HlLower, row:Int, from:Int, registers:Array<Int>):Array<Int> {
		var body = lower.requireBody(), count = body.operandCount(row);
		lower.operandRegisterScratch.truncate(0);
		for (index in from...count)
			lower.operandRegisterScratch.push(HlSymbolLower.requireRegister(lower, body.operand(row, index),
				registers));
		return lower.operandRegisterScratch;
	}

	static function lowerCall(lower:HlLower, row:Int, output:IrValueId, block:Int, fusedCondition:Int,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder, uses:Array<Int>,
			nonNull:compiler.ir.IrPassScratch.IrValueMarks, firstBinding:Array<Int>):Void {
		var body = lower.requireBody();
		var functionSym = body.symbol(row),
			functionName = functionSym.name,
			kind = HlLoweringDecisions.classifyCall(functionName, functionSym.intrinsic());
		if ((output:Int) == fusedCondition) {
			switch kind {
				case ReferenceIdentity:
					// A reference-identity test ending its block: compare the two pointers and jump, with no Bool.
					var pointers = identityPointers(lower, row, instructions, registers, registerTypes);
					HlControlFlowLower.setFusedComparison(lower, 2, false, false, pointers[0], pointers[1], false);
				case StringEqual:
				// Emitted directly at the `Branch` terminator (`lowerStringEqualBranch`) with no intermediate Bool.
				default:
					throw new InternalError('Call of $functionName fused into a branch');
			}
			return;
		}
		switch kind {
			case ReceiverCheck:
				// A previous successful dereference or check may already have proved this SSA receiver non-null.
				if (!nonNull.has(row))
					instructions.emit(HlOp.NullCheck,
						HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case StringEqual:
				HlIntrinsicLower.lowerStringEqual(lower, row, output, functionName, registers, registerTypes,
					instructions, nonNull);
			case StringHash:
				// The hash the string keeps (`HlSymbolTable.internStringObject`), read in place; when it has none yet, or for null,
				// the runtime's, which computes and keeps it.
				var value = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					header = HlSymbolLower.temporaryRegisterType(lower,
						HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
					slow = HlSymbolLower.freshLabel(lower),
					done = HlSymbolLower.freshLabel(lower);
				instructions.emit(HlOp.JumpNull, value, slow);
				instructions.emit(HlOp.UnsafeCast, header, value);
				instructions.emit(HlOp.FieldGet, result, header,
					compiler.backend.hl.incremental.HlSymbolTable.STRING_HASH_FIELD);
				instructions.emit(HlOp.JumpNotEqual, result,
					HlArrayLower.constantRegister(lower, 0, instructions, registerTypes), done);
				instructions.emit(HlOp.Label, slow);
				instructions.emit(HlOp.Call1, result, requireFunction(lower, functionName), value);
				instructions.emit(HlOp.Label, done);
			case ReferenceIdentity:
				var pointers = identityPointers(lower, row, instructions, registers, registerTypes);
				lowerEqualityBool(lower, pointers[0], pointers[1], output, instructions, registers, registerTypes);
			case ObjectClassId:
				// An object's class id is two loads the JIT inlines (`std.class_id`); an interface value's is its object's, which the
				// runtime's `__object_class_id` unwraps; any other value (null reads as `void`) has none.
				var value = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					type = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
					kind = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
					notObject = HlSymbolLower.freshLabel(lower),
					done = HlSymbolLower.freshLabel(lower);
				instructions.emit(HlOp.LoadInt, result, HlSymbolLower.internInt(lower, -1));
				instructions.emit(HlOp.GetType, type, value);
				instructions.emit(HlOp.GetTID, kind, type);
				instructions.emit(HlOp.JumpNotEqual, kind,
					HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.Obj, instructions, registerTypes),
					notObject);
				instructions.emit(HlOp.Call1, result, requireFunction(lower, HlLoweringDecisions.CLASS_ID), value);
				instructions.emit(HlOp.Jump, done);
				instructions.emit(HlOp.Label, notObject);
				instructions.emit(HlOp.JumpNotEqual, kind,
					HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.Virtual, instructions,
					registerTypes), done);
				instructions.emit(HlOp.Call1, result, requireFunction(lower, functionName), value);
				instructions.emit(HlOp.Label, done);
			case WordBits:
				if (body.operandCount(row) != 1
					|| !compiler.ir.passes.scalars.IrScalarWordBits.valid(functionSym.intrinsic(),
					body.valueType(body.operand(row, 0)), body.valueType(output)))
					throw new InternalError("Invalid scalar word transport signature");
				var scalar = functionSym.intrinsic() == compiler.ir.IrIntrinsic.ScalarWordPack
					? body.valueType(body.operand(row, 0)) : body.valueType(output);
				if (compiler.ir.IrVerifier.sameType(scalar, IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_CALLBACK)))
					throw new InternalError("HashLink callbacks belong in the reference lane");
				instructions.emit(HlOp.UnsafeCast,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case LaneReference:
				instructions.emit(HlOp.UnsafeCast,
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers));
			case ResultArea:
				instructions.emit(HlOp.StackArea, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlLoweringDecisions.resultAreaSize(body, row));
			case AreaStore:
				instructions.emit(HlOp.SetMem, HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
					HlSymbolLower.requireRegister(lower, body.operand(row, 2), registers));
			case AreaLoad:
				instructions.emit(HlOp.GetMem, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
					HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
					HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers));
			case ArrayPush, BytesGet, BytesSet:
				lowerRuntimeFastPath(lower, row, output, functionName, kind, instructions, registers, registerTypes);
			case ValueArrayRead:
				var inlineSlot = HlLoweringDecisions.inlineValueArraySlot(body, row),
					used = uses[output] != 0 || firstBinding[output] >= 0;
				if (inlineSlot != null)
					HlArrayLower.lowerValueArrayRead(lower, row, output, inlineSlot, functionSym, used, block,
						instructions, registers,
						registerTypes);
				else if (used || !lower.arrayBounds.isElement(body.operand(row, 0), body.operand(row, 1), true))
					lowerPlainCall(lower, row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayWrite:
				var inlineStore = HlLoweringDecisions.inlineValueArrayStore(body, row);
				if (inlineStore != null)
					HlArrayLower.lowerValueArrayWrite(lower, row, output, inlineStore, functionSym, block, instructions,
						registers,
						registerTypes);
				else
					lowerPlainCall(lower, row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayValidate | ValueArrayCheckIndex | ValueArrayMark
				if (!HlLoweringDecisions.readsInline(body.valueType(body.operand(row, 0)))):
				lowerPlainCall(lower, row, output, functionSym, instructions, registers, registerTypes);
			case ValueArrayValidate | ValueArrayCheckIndex:
				HlArrayLower.requireElement(lower, row, kind == ValueArrayValidate,
					requireFunctionBySymbol(lower, functionSym),
					HlSymbolLower.defineRegister(lower, output, registers, registerTypes), block, instructions,
					registers, registerTypes);
			case ValueArrayMark:
				HlArrayLower.lowerValueArrayMark(lower, row, output, functionSym, block, instructions, registers,
					registerTypes);
			case Plain:
				switch lower.inlineRuntimeNatives.get(functionSym.id) {
					case "__string_utf8_length":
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
					case "__string_byte_at":
						// Matches `native/runtime/strings.c`: 0 for null or out of range, else the UTF-8 byte.
						var str = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
							index = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
							result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
							header = HlSymbolLower.temporaryRegisterType(lower,
								HlSymbolLower.internRuntimeHeader(lower, StringHeader), registerTypes),
							byteLength = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
							bytes = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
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
					case "__bytes_held":
						// Matches `native/runtime/bytes.c`: the data while the bytes are at least `end` long, else null.
						var bytes = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
							end = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
							result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
							header = HlSymbolLower.temporaryRegisterType(lower,
								HlSymbolLower.internRuntimeHeader(lower, BytesHeader), registerTypes),
							length = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
							done = HlSymbolLower.freshLabel(lower);
						instructions.emit(HlOp.LoadNull, result);
						if (!nonNull.has(row))
							instructions.emit(HlOp.JumpNull, bytes, done);
						instructions.emit(HlOp.UnsafeCast, header, bytes);
						instructions.emit(HlOp.FieldGet, length, header, 1);
						instructions.emit(HlOp.JumpSignedLess, length, end, done);
						instructions.emit(HlOp.FieldGet, result, header, 0);
						instructions.emit(HlOp.Label, done);
					case "__array_get_any":
						// Fast path: when `array->at == &hlt_dyn` (a native `Array<Dynamic>`), read directly via OGetArray.
						var array = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
							index = HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
							result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
							header = HlSymbolLower.temporaryRegisterType(lower,
								HlSymbolLower.internRuntimeHeader(lower, ArrayHeader), registerTypes),
							rawAt = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
							actualType = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
							dynType = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
							slow = HlSymbolLower.freshLabel(lower),
							done = HlSymbolLower.freshLabel(lower);
						if (!nonNull.has(row))
							instructions.emit(HlOp.JumpNull, array, slow);
						instructions.emit(HlOp.UnsafeCast, header, array);
						instructions.emit(HlOp.FieldGet, rawAt, header, 0);
						instructions.emit(HlOp.UnsafeCast, actualType, rawAt);
						HlIntrinsicLower.typeValue(lower, dynType, IrType.Dyn, instructions, registerTypes);
						instructions.emit(HlOp.JumpNotEqual, actualType, dynType, slow);
						instructions.emit(HlOp.ArrayGet, result, array, index);
						instructions.emit(HlOp.Jump, done);
						instructions.emit(HlOp.Label, slow);
						instructions.emit(HlOp.Call2, result, requireFunction(lower, functionName), array, index);
						instructions.emit(HlOp.Label, done);
					case "__reflect_field":
						// Constant-name field read through HashLink's pre-hashed `ODynGet` when the runtime native is
						// called directly, for a name no class stores in slots (`slotFieldNames`), which the native joins. The VM
						// hashes an `ODynGet` name's UTF-8 bytes, and the runtime a field name's UTF-16 units: they agree on ASCII only.
						var nameDef = body.definingRow(body.operand(row, 1));
						if (nameDef >= 0 && body.opcode(nameDef) == IrOpcode.ConstString
							&& HlIntrinsicLower.isAscii(body.string(nameDef))
							&& !lower.slotFieldNames.exists(body.string(nameDef))) {
							var fieldName = body.string(nameDef),
								object = HlSymbolLower.requireRegister(lower, body.operand(row, 0), registers),
								fusedCastRow = HlIntrinsicLower.findFusedDynGetCast(lower, body, block, row, output,
									uses, firstBinding),
								fusedScalar:Null<IrType> = fusedCastRow >= 0
									? body.valueType(body.output(fusedCastRow)) : null,
								result = fusedCastRow >= 0
									? HlSymbolLower.defineRegister(lower, body.output(fusedCastRow), registers,
									registerTypes)
									: HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
								type = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
								kind = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
								fast = HlSymbolLower.freshLabel(lower),
								done = HlSymbolLower.freshLabel(lower);
							if (fusedCastRow >= 0) {
								lower.fusedDynGetCasts.push(fusedCastRow);
								switch fusedScalar {
									case I32: instructions.emit(HlOp.LoadInt, result,
										HlSymbolLower.internInt(lower, 0));
									case F64: instructions.emit(HlOp.LoadFloat, result,
										HlSymbolLower.internFloat(lower, 0.0));
									case Bool: instructions.emit(HlOp.LoadBool, result, 0);
									default:
								}
							} else
								instructions.emit(HlOp.LoadNull, result);
							if (!nonNull.has(row))
								instructions.emit(HlOp.JumpNull, object, done);
							instructions.emit(HlOp.GetType, type, object);
							instructions.emit(HlOp.GetTID, kind, type);
							instructions.emit(HlOp.JumpEqual, kind,
								HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.Obj, instructions,
								registerTypes), fast);
							instructions.emit(HlOp.JumpEqual, kind,
								HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.DynObj, instructions,
								registerTypes), fast);
							instructions.emit(HlOp.JumpEqual, kind,
								HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.Virtual, instructions,
								registerTypes),
								fast);
							instructions.emit(HlOp.JumpNotEqual, kind,
								HlArrayLower.constantRegister(lower, compiler.backend.hl.HlType.Struct, instructions,
								registerTypes), done);
							instructions.emit(HlOp.Label, fast);
							instructions.emit(HlOp.DynGet, result, object,
								HlSymbolLower.internString(lower, fieldName));
							instructions.emit(HlOp.Label, done);
						} else {
							lowerPlainCall(lower, row, output, functionSym, instructions, registers, registerTypes);
						}
					default:
						lowerPlainCall(lower, row, output, functionSym, instructions, registers, registerTypes);
				}
		}
	}

	/** Whether a call of kind `kind` compares two pointers, so that ending its block it can become the branch itself. */
	static function isPointerTest(kind:HlCallKind):Bool
		return switch kind {
			case ReferenceIdentity: true;
			default: false;
		};

	/** Bool `output`: whether registers `left` and `right` are equal. */
	static function lowerEqualityBool(lower:HlLower, left:Int, right:Int, output:IrValueId, instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
			yes = HlSymbolLower.freshLabel(lower),
			done = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.JumpEqual, left, right, yes);
		instructions.emit(HlOp.LoadBool, result, 0);
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, yes);
		instructions.emit(HlOp.LoadBool, result, 1);
		instructions.emit(HlOp.Label, done);
	}

	/** A call of function `functionSym` with `row`'s operands. */
	static function lowerPlainCall(lower:HlLower, row:Int, output:IrValueId, functionSym:IrSymbol,
			instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody();
		var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		var functionIndex = requireFunctionBySymbol(lower, functionSym);
		var args = operandRegisters(lower, row, 0, registers);
		if (lower.receiverQueries.exists(functionSym.id))
			for (index in 0...args.length)
				switch body.valueType(body.operand(row, index)) {
					case Function(_, _):
						var dynamicClosure = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes);
						instructions.emit(HlOp.UnsafeCast, dynamicClosure, args[index]);
						args[index] = dynamicClosure;
					default:
				}
		switch args.length {
			case 0: instructions.emit(HlOp.Call0, destination, functionIndex);
			case 1: instructions.emit(HlOp.Call1, destination, functionIndex, args[0]);
			case 2: instructions.emit(HlOp.Call2, destination, functionIndex, args[0], args[1]);
			default: instructions.emitPool(HlOp.CallN, destination, functionIndex, args);
		}
	}

	static function lowerCNativeCall(lower:HlLower, row:Int, output:IrValueId, registers:Array<Int>,
			registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = lower.requireBody();
		var functionSym = body.symbol(row),
			functionName = functionSym.name,
			argumentCount = body.operandCount(row);
		var native = lower.cNatives.get(functionSym.id);
		if (native == null)
			throw new InternalError('Unknown ordinary C function "$functionName"');
		var direct = HlLoweringDecisions.directCNative(native);
		if (direct != null) {
			lowerDirectCNativeCall(lower, row, output, native, direct, registers, registerTypes, instructions);
			return;
		}
		var invocation = HlLoweringDecisions.cNativeInvocation(native, argumentCount);
		var callArguments = [for (_ in 0...3) HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes)];
		for (index in 0...3)
			instructions.emit(HlOp.LoadString, callArguments[index],
				HlSymbolLower.internString(lower, invocation.strings[index]));
		var resultNullable = invocation.nullable;
		if (resultNullable != null) {
			var ownership = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
				release = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
				nullable = HlSymbolLower.temporaryRegister(lower, IrType.Bool, registerTypes);
			instructions.emit(HlOp.LoadString, ownership, HlSymbolLower.internString(lower, invocation.strings[3]));
			instructions.emit(HlOp.LoadString, release, HlSymbolLower.internString(lower, invocation.strings[4]));
			instructions.emit(HlOp.LoadBool, nullable, (resultNullable ? 1 : 0));
			callArguments.push(ownership);
			callArguments.push(release);
			if (invocation.strings.length > 5) {
				var length = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
				instructions.emit(HlOp.LoadString, length, HlSymbolLower.internString(lower, invocation.strings[5]));
				callArguments.push(length);
			}
			callArguments.push(nullable);
		}
		for (index in 0...argumentCount) {
			var argument = body.operand(row, index),
				boxed = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes);
			if (lower.scratch.nullValues[argument])
				instructions.emit(HlOp.LoadNull, boxed);
			else
				HlIntrinsicLower.emitToDyn(lower, instructions, boxed,
					HlSymbolLower.requireRegister(lower, argument, registers), body.valueType(argument),
					registerTypes);
			callArguments.push(boxed);
		}
		var dynamicResult = HlSymbolLower.temporaryRegister(lower, invocation.result, registerTypes);
		instructions.emitPool(HlOp.CallN, dynamicResult, requireFunction(lower, invocation.invoker), callArguments);
		if (invocation.isVoid)
			HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		else if (!invocation.castsResult)
			instructions.emit(HlOp.Move, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
				dynamicResult);
		else
			instructions.emit(HlOp.SafeCast, HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
				dynamicResult);
	}

	/**
	 * A direct call of ordinary C function `native` (`HlLoweringDecisions.directCNative`), in the GC's blocking mode as the
	 * dispatch made it, since C code may block on another thread that needs a collection; a `@nonBlocking` one (`IrCNative.blocking`) returns
	 * promptly, and is called outside it. A narrow integer is converted to its C type both ways, as the dispatch's libffi did,
	 * and a `bool32` result is true when it is not zero. A managed Bytes argument
	 * is its data pointer, read from the object (`HlLoweringDecisions.BYTES_DATA_OFFSET`), or null for a null one; the object
	 * stays in its own register across the call, which keeps the data alive.
	 */
	static function lowerDirectCNativeCall(lower:HlLower, row:Int, output:IrValueId, native:IrCNative,
			direct:DirectCNative,
			registers:Array<Int>,
			registerTypes:Array<Int>, instructions:HlBodyBuilder):Void {
		var body = lower.requireBody(), arguments:Array<Int> = [];
		for (index in 0...direct.arguments.length) {
			var code = direct.arguments[index], value = body.operand(row, index), type = native.arguments[index];
			if (lower.scratch.nullValues[value]) {
				var empty = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
				instructions.emit(HlOp.LoadNull, empty);
				arguments.push(empty);
				continue;
			}
			var source = HlSymbolLower.requireRegister(lower, value, registers);
			arguments.push(switch [code, type] {
				case [_, IrType.Bool]:
					var converted = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
						done = HlSymbolLower.freshLabel(lower);
					instructions.emit(HlOp.LoadInt, converted, HlSymbolLower.internInt(lower, 0));
					instructions.emit(HlOp.JumpFalse, source, done);
					instructions.emit(HlOp.LoadInt, converted, HlSymbolLower.internInt(lower, 1));
					instructions.emit(HlOp.Label, done);
					converted;
				case [CValueCode.F32, IrType.F64]:
					var converted = HlSymbolLower.temporaryRegister(lower, IrType.F32, registerTypes);
					instructions.emit(HlOp.ToSFloat, converted, source);
					converted;
				case [CValueCode.I8 | CValueCode.U8 | CValueCode.I16 | CValueCode.U16, _]:
					var converted = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
					narrowInteger(lower, converted, source, code, registerTypes, instructions);
					converted;
				case [_, type] if (HlLoweringDecisions.isManagedBytes(type)):
					var object = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes),
						data = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
						done = HlSymbolLower.freshLabel(lower);
					instructions.emit(HlOp.LoadNull, data);
					instructions.emit(HlOp.JumpNull, source, done);
					instructions.emit(HlOp.UnsafeCast, object, source);
					instructions.emit(HlOp.GetMem, data, object,
						HlArrayLower.constantRegister(lower, HlLoweringDecisions.BYTES_DATA_OFFSET, instructions,
						registerTypes));
					instructions.emit(HlOp.Label, done);
					data;
				case _: source;
			});
		}
		function setBlocking(enabled:Bool):Void {
			if (!native.blocking)
				return;
			var flag = HlSymbolLower.temporaryRegister(lower, IrType.Bool, registerTypes);
			instructions.emit(HlOp.LoadBool, flag, (enabled ? 1 : 0));
			instructions.emit(HlOp.Call1, HlSymbolLower.temporaryRegister(lower, IrType.Void, registerTypes),
				requireFunction(lower, HlLoweringDecisions.BLOCKING_NATIVE), flag);
		}
		setBlocking(true);
		var resultType = HlLoweringDecisions.directCType(direct.result),
			result = HlSymbolLower.temporaryRegister(lower, resultType, registerTypes);
		instructions.emitPool(HlOp.CallN, result, requireFunction(lower, native.name), arguments);
		setBlocking(false);
		if (direct.result == CValueCode.Void) {
			HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
			return;
		}
		var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		switch [direct.result, native.result] {
			case [_, IrType.Bool]:
				var done = HlSymbolLower.freshLabel(lower);
				instructions.emit(HlOp.LoadBool, destination, 1);
				instructions.emit(HlOp.JumpNotEqual, result,
					HlArrayLower.constantRegister(lower, 0, instructions, registerTypes), done);
				instructions.emit(HlOp.LoadBool, destination, 0);
				instructions.emit(HlOp.Label, done);
			case [CValueCode.F32, IrType.F64]:
				instructions.emit(HlOp.ToSFloat, destination, result);
			case [CValueCode.I8 | CValueCode.U8 | CValueCode.I16 | CValueCode.U16, _]:
				narrowInteger(lower, destination, result, direct.result, registerTypes, instructions);
			case _:
				instructions.emit(HlOp.Move, destination, result);
		}
	}

	/** Throws unless the function `sym` names can be a function value: an ordinary C function only as `cNativeValue` allows. */
	static function requireFunctionValue(lower:HlLower, sym:IrSymbol):Void {
		var native = lower.cNatives.get(sym.id);
		if (native != null && !HlLoweringDecisions.cNativeValue(native))
			throw new InternalError('C function "${sym.name}" cannot be a function value: its values need a conversion or the runtime\'s dispatch');
	}

	/** `destination` set to `source` converted to narrow C integer `code` and back to I32: sign- or zero-extended. */
	static function narrowInteger(lower:HlLower, destination:Int, source:Int, code:CValueCode, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var bits = code == CValueCode.I8 || code == CValueCode.U8 ? 8 : 16;
		if (code == CValueCode.U8 || code == CValueCode.U16) {
			instructions.emit(HlOp.BitAnd, destination, source,
				HlArrayLower.constantRegister(lower, (1 << bits) - 1, instructions, registerTypes));
			return;
		}
		var shift = HlArrayLower.constantRegister(lower, 32 - bits, instructions, registerTypes);
		instructions.emit(HlOp.ShiftLeft, destination, source, shift);
		instructions.emit(HlOp.ShiftRight, destination, destination, shift);
	}

	/** The two references a reference-identity test compares, as raw pointers. */
	static function identityPointers(lower:HlLower, row:Int, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):Array<Int> {
		var body = lower.requireBody();
		var pointers = lower.scratch.identityPointers;
		pointers.truncate(0);
		for (index in 0...body.operandCount(row)) {
			var source = HlSymbolLower.requireRegister(lower, body.operand(row, index), registers);
			var pointer = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.UnsafeCast, pointer, source);
			pointers.push(pointer);
		}
		return pointers;
	}

	/** An array push or byte read or write: the common case inline, the native on the slow path. */
	static function lowerRuntimeFastPath(lower:HlLower, row:Int, output:IrValueId, name:String, kind:HlCallKind,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody();
		var push = kind == ArrayPush, get = kind == BytesGet;
		var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		var args = operandRegisters(lower, row, 0, registers);
		var slow = HlSymbolLower.freshLabel(lower),
			done = HlSymbolLower.freshLabel(lower);
		var size = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		// The array was checked before the row (`HlLoweringDecisions.receiverOf`); null bytes take the native.
		if (!push)
			instructions.emit(HlOp.JumpNull, args[0], slow);
		// The header is read through an object type laid out like it: one field access per header field. The fast path falls
		// through; the slow path is the native, which keeps allocation and error behavior.
		var header = HlSymbolLower.temporaryRegisterType(lower,
			HlSymbolLower.internRuntimeHeader(lower, push ? ArrayHeader : BytesHeader), registerTypes);
		instructions.emit(HlOp.UnsafeCast, header, args[0]);
		if (push) {
			var capacity = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			var one = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.FieldGet, size, header, 1);
			instructions.emit(HlOp.FieldGet, capacity, header, 2);
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, size, capacity, slow);
			instructions.emit(HlOp.LoadInt, one, HlSymbolLower.internInt(lower, 1));
			instructions.emit(HlOp.Add, destination, size, one);
			instructions.emit(HlOp.FieldSet, header, 1, destination);
			var data = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.RefData, data, args[0]);
			var parts = IrArrayNatives.parse(name);
			switch parts == null ? null : parts.element {
				// An 8- or 16-bit element is written at its byte offset; it holds no reference to record.
				case I8 | U8:
					instructions.emit(HlOp.SetI8, data, size, args[1]);
				case I16 | U16:
					var offset = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
					instructions.emit(HlOp.Add, offset, size, size);
					instructions.emit(HlOp.SetI16, data, offset, args[1]);
				default:
					// OSetref performs the managed store/write barrier without OSetArray's native bounds helper.
					var slot = HlSymbolLower.temporaryRegisterType(lower,
						HlSymbolLower.internReference(lower, body.valueType(body.operand(row, 1))),
						registerTypes);
					instructions.emit(HlOp.UnsafeCast, slot, data);
					instructions.emit(HlOp.RefOffset, slot, slot, size);
					instructions.emit(HlOp.Setref, slot, args[1]);
			}
		} else {
			var data = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes);
			instructions.emit(HlOp.FieldGet, size, header, 1);
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, args[1], size, slow);
			instructions.emit(HlOp.FieldGet, data, header, 0);
			if (get)
				instructions.emit(HlOp.GetI8, destination, data, args[1]);
			else {
				instructions.emit(HlOp.SetI8, data, args[1], args[2]);
				instructions.emit(HlOp.LoadBool, destination, 1);
			}
		}
		instructions.emit(HlOp.Jump, done);
		instructions.emit(HlOp.Label, slow);
		if (args.length == 2)
			instructions.emit(HlOp.Call2, destination, requireFunction(lower, name), args[0], args[1]);
		else
			instructions.emitPool(HlOp.CallN, destination, requireFunction(lower, name), args);
		instructions.emit(HlOp.Label, done);
	}

	/** The implementing function of `name` when `value` is an instance of a value class, whose methods are not virtual. */
	static function valueMethodFunction(lower:HlLower, valueType:IrType, object:IrValueId, name:String):Null<String> {
		if (!valueType.match(Obj(_)))
			return null;
		var descriptor = lower.view.shapeById(lower.requireBody().valueSymbolId(object));
		if (descriptor == null || !descriptor.isValue)
			return null;
		for (method in descriptor.methods)
			if (method.name == name)
				return method.functionName.name;
		return null;
	}

	/**
	 * The implementing function of `name` on `value`'s object type when the published prototype has no slot for it: a
	 * method a live patch added. The patch planner lets one in only when nothing overrides it and it overrides nothing, so
	 * a direct call reaches the method every receiver has.
	 */
	static function addedMethodFunction(lower:HlLower, valueType:IrType, name:String):Null<String> {
		var typeName = switch valueType {
			case Obj(objectSym): objectSym.name();
			default: return null;
		};
		var slots = lower.symbols.objectMethodSlots(typeName), reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordMethodSlotKnown(typeName, name, HlRemap.methodSlotAnswer(lower.symbols, typeName, name));
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordMethodSlotKnown(typeName, name,
				HlRemap.methodSlotAnswer(lower.symbols, typeName, name), keys,
				lower.recordedAnswers);
		var nameId = SymbolTable.known(name);
		if (slots == null || (!nameId.isNone() && slots.exists(nameId)))
			return null;
		var owner:Null<String> = typeName;
		while (owner != null) {
			var descriptor = lower.view.shape(owner);
			if (descriptor == null)
				return null;
			for (method in descriptor.methods)
				if (method.name == name)
					return method.functionName.name;
			owner = descriptor.base == null ? null : ValueText.of(descriptor.base);
		}
		return null;
	}

	static function requireObjectMethod(lower:HlLower, valueType:IrType, value:IrValueId, name:String):Int {
		var typeName = switch valueType {
			case Obj(valueSym): valueSym.name();
			case Virtual(interfaceSym):
				throw new InternalError('The interface call ${interfaceSym.name()}.$name reached HashLink: it calls its dispatch entry (IrInterfaceDispatch)');
			default: throw new InternalError('IR value ${(value : Int)} is not an object');
		};
		var slot = lower.symbols.requireObjectMethodIndex(typeName, name), reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordMethodSlot(typeName, name, slot);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordMethodSlot(typeName, name, slot, keys, lower.recordedAnswers);
		return slot;
	}

	static function addFunctionName(lower:HlLower, name:String, index:Int):Void {
		if (lower.functionIndices.exists(name))
			throw new InternalError('Duplicate IR function "$name"');
		lower.functionIndices.set(name, index);
	}

	static function requireFunction(lower:HlLower, name:String):Int {
		var index = lower.functionIndices.get(name);
		if (index == null)
			throw new InternalError('Unknown IR function "$name"');
		var reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordFunctionRef(name, index);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordFunctionRef(name, index, keys, lower.recordedAnswers);
		return index;
	}

	/** Fast `IrSymbol.id` lookup of a function index (zero string hashing when `functionIndicesBySymbolId` is populated). */
	static function requireFunctionBySymbol(lower:HlLower, sym:IrSymbol):Int {
		var byId = lower.functionIndicesBySymbolId;
		var index = byId != null ? byId.get(sym.id) : lower.functionIndices.get(sym.name);
		if (index == null)
			index = lower.functionIndices.get(sym.name);
		if (index == null)
			throw new InternalError('Unknown IR function "${sym.name}"');
		var reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordFunctionRef(sym.name, index);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordFunctionRef(sym.name, index, keys, lower.recordedAnswers);
		return index;
	}
}
