package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlFunction.HlDebugLocation;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlLoweringDecisions.InlineValueSlot;
import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;

/** Array element access: value arrays as raw memory, and the checks on their elements. */
@:allow(compiler.backend.hl.lower)
class HlArrayLower {
	/**
	 * Checks the element an access at `row` names, inline and once for the accesses of it that follow in the block
	 * (`HlArrayBounds.proveElement`): its array's header leads to a value array (`valueArrayView`), the index is in range (unless a
	 * loop that resizes nothing proved it) and, if `present`, the element was written, for arrays that keep a bit for that. When
	 * one does not hold it calls `native`, the row's own, which finds the same and raises its error: it never comes back, so the
	 * call is written after the function's blocks (`emitElementFailures`), where it makes nothing of a loop live across a call. A
	 * function with a try has it here: the VM asks that what runs inside a try be written between it and its handler.
	 */
	static function requireElement(lower:HlLower, row:Int, present:Bool, native:Int, result:Int, block:Int,
			instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (lower.arrayBounds.isElement(array, index, present))
			return;
		var register = HlSymbolLower.requireRegister(lower, index, registers),
			view = valueArrayView(lower, array, instructions, registers, registerTypes),
			tested = lower.arrayBounds.isElement(array, index, false),
			ranged = tested || lower.arrayBounds.provenByLoop(array, index, block),
			asksPresence = present && HlLoweringDecisions.hasValidity(body.valueType(array)),
			slow = !tested || asksPresence ? HlSymbolLower.freshLabel(lower) : -1,
			ready = asksPresence || lower.hasTry ? HlSymbolLower.freshLabel(lower) : -1;
		if (!tested)
			instructions.emit(HlOp.JumpNull, view.array, slow);
		if (asksPresence) {
			// The usual array has no unwritten element: one comparison proves both that the index is in range and the element there.
			var written = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, written, view.array,
				constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_PRESENT_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedLess, register, written, ready);
		}
		if (!ranged) {
			var size = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, size, view.array,
				constantRegister(lower, HlLoweringDecisions.ARRAY_SIZE_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, register, size, slow);
		}
		if (asksPresence) {
			instructions.emit(HlOp.JumpEqual, presenceBit(lower, register, view, instructions, registerTypes),
				constantRegister(lower, 0, instructions, registerTypes), slow);
			if (!lower.hasTry)
				instructions.emit(HlOp.Label, ready);
		}
		if (slow >= 0) {
			var failure:ElementFailure = {
				label: slow,
				row: row,
				native: native,
				result: result
			};
			if (lower.hasTry) {
				instructions.emit(HlOp.Jump, ready);
				emitElementFailure(lower, failure, instructions, registers, registerTypes);
				instructions.emit(HlOp.Label, ready);
			} else
				lower.elementFailures.push(failure);
		}
		lower.arrayBounds.proveElement(array, index, present);
	}

	/** The calls the checks of elements go to when they fail (`requireElement`), after the function's last block. */
	static function emitElementFailures(lower:HlLower, instructions:HlBodyBuilder,
			debugLocations:Array<HlDebugLocation>,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		for (failure in lower.elementFailures) {
			var start = instructions.length;
			emitElementFailure(lower, failure, instructions, registers, registerTypes);
			HlControlFlowLower.appendDebugLocations(lower, debugLocations, instructions.length - start,
				lower.requireBody().position(failure.row));
		}
		lower.elementFailures.truncate(0);
	}

	static function emitElementFailure(lower:HlLower, failure:ElementFailure, instructions:HlBodyBuilder,
			registers:Array<Int>,
			registerTypes:Array<Int>):Void {
		instructions.emit(HlOp.Label, failure.label);
		instructions.emitPool(HlOp.CallN, failure.result, failure.native,
			HlCallLower.operandRegisters(lower, failure.row, 0, registers));
		// The code must end here for the VM too: the call has thrown.
		var neverThrown = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes);
		instructions.emit(HlOp.LoadNull, neverThrown);
		instructions.emit(HlOp.Throw, neverThrown);
	}

	/** A register that is not 0 when the element at `index` of the value array `view` was written. */
	static function presenceBit(lower:HlLower, index:Int, view:ValueArrayView, instructions:HlBodyBuilder,
			registerTypes:Array<Int>):Int {
		var bits = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes),
			byteIndex = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			byte = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			bit = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, bits, view.array,
			constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_VALIDITY_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, byteIndex, index,
			constantRegister(lower, 3, instructions, registerTypes));
		instructions.emit(HlOp.Add, byteIndex, byteIndex,
			constantRegister(lower, HlLoweringDecisions.LANE_HEADER_BYTES, instructions, registerTypes));
		instructions.emit(HlOp.GetI8, byte, bits, byteIndex);
		instructions.emit(HlOp.BitAnd, bit, index, constantRegister(lower, 7, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, byte, byte, bit);
		instructions.emit(HlOp.BitAnd, byte, byte, constantRegister(lower, 1, instructions, registerTypes));
		return byte;
	}

	/**
	 * Where the slot of the element an access at `row` names lies in the scalar lane, whose base is `data`: `index * stride + offset`,
	 * after the lane's type word. The product is kept for the element's other slots in the block.
	 */
	static function scalarSlotPosition(lower:HlLower, row:Int, slot:InlineValueSlot, view:ValueArrayView,
			instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Int {
		var body = lower.requireBody(),
			key = lower.arrayBounds.pair(body.operand(row, 0), body.operand(row, 1)),
			base = lower.elementOffsets.get(key);
		if (base == null) {
			base = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.Mul, base, HlSymbolLower.requireRegister(lower, body.operand(row, 1), registers),
				view.strideBytes);
			lower.elementOffsets.set(key, base);
		}
		var position = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.Add, position, base,
			constantRegister(lower, HlLoweringDecisions.LANE_HEADER_BYTES + (slot.offset >> 3), instructions,
			registerTypes));
		return position;
	}

	/**
	 * Loads the reference lane of `view` into `data`, and gives where the reference `slot` of the element at `index` lies in it, after
	 * the lane's type word.
	 */
	static function referenceSlotPosition(lower:HlLower, index:IrValueId, slot:InlineValueSlot, view:ValueArrayView,
			data:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Int {
		var stride = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes),
			position = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_REFERENCES_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.GetMem, stride, view.array,
			constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET, instructions,
			registerTypes));
		instructions.emit(HlOp.Mul, position, HlSymbolLower.requireRegister(lower, index, registers), stride);
		instructions.emit(HlOp.ShiftLeft, position, position, constantRegister(lower, 3, instructions, registerTypes));
		instructions.emit(HlOp.Add, position, position,
			constantRegister(lower, HlLoweringDecisions.LANE_HEADER_BYTES + slot.offset * 8, instructions,
			registerTypes));
		return position;
	}

	/**
	 * A read of a value array element's scalar or reference, inline (`VALUE_ARRAY_ACCESS.md`): the element checked (`requireElement`),
	 * a load from its lane. A read nothing uses (`used`) only checks.
	 */
	static function lowerValueArrayRead(lower:HlLower, row:Int, output:IrValueId, slot:InlineValueSlot, native:IrSymbol,
			used:Bool, block:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (!used && lower.arrayBounds.isElement(array, index, true))
			return;
		var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		requireElement(lower, row, true, HlCallLower.requireFunctionBySymbol(lower, native), destination, block,
			instructions, registers,
			registerTypes);
		if (!used)
			return;
		var view = valueArrayView(lower, array, instructions, registers, registerTypes),
			data = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes);
		if (slot.reference) {
			instructions.emit(HlOp.GetMem, destination, data,
				referenceSlotPosition(lower, index, slot, view, data, instructions, registers, registerTypes));
			return;
		}
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(lower, HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		var position = scalarSlotPosition(lower, row, slot, view, instructions, registers, registerTypes);
		// A Bool loads as one, at its own width.
		switch body.valueType(output) {
			case Bool: instructions.emit(HlOp.GetMem, destination, data, position);
			default:
				switch slot.width {
					case 8: instructions.emit(HlOp.GetI8, destination, data, position);
					case 16: instructions.emit(HlOp.GetI16, destination, data, position);
					default: instructions.emit(HlOp.GetMem, destination, data, position);
				}
		}
		if (slot.signed && slot.width < 32) {
			var shift = constantRegister(lower, 32 - slot.width, instructions, registerTypes);
			instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
			instructions.emit(HlOp.ShiftRight, destination, destination, shift);
		}
	}

	/**
	 * A write of a value array element's scalar or reference, inline as the reads are (`lowerValueArrayRead`). An element is present
	 * once its write marks it (`__value_array_mark`), so a write asks only that the index is in range. The VM's `SetMem` of a
	 * reference goes through the collector's write barrier.
	 */
	static function lowerValueArrayWrite(lower:HlLower, row:Int, output:IrValueId, slot:InlineValueSlot,
			native:IrSymbol, block:Int,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody(),
			source = HlSymbolLower.requireRegister(lower, body.operand(row, body.operandCount(row) - 1), registers);
		requireElement(lower, row, false, HlCallLower.requireFunctionBySymbol(lower, native),
			HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
			block,
			instructions, registers, registerTypes);
		var view = valueArrayView(lower, body.operand(row, 0), instructions, registers, registerTypes),
			data = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes);
		if (slot.reference) {
			var place = referenceSlotPosition(lower, body.operand(row, 1), slot, view, data, instructions, registers,
				registerTypes);
			instructions.emit(HlOp.SetMem, data, place, source);
			return;
		}
		instructions.emit(HlOp.GetMem, data, view.array,
			constantRegister(lower, HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		var position = scalarSlotPosition(lower, row, slot, view, instructions, registers, registerTypes);
		switch slot.width {
			case 8: instructions.emit(HlOp.SetI8, data, position, source);
			case 16: instructions.emit(HlOp.SetI16, data, position, source);
			default: instructions.emit(HlOp.SetMem, data, position, source);
		}
	}

	/** Marks a value array element written: the native, unless its bit is set, as it is for every write but the first. */
	static function lowerValueArrayMark(lower:HlLower, row:Int, output:IrValueId, native:IrSymbol, block:Int,
			instructions:HlBodyBuilder,
			registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody(), array = body.operand(row, 0), index = body.operand(row, 1);
		if (lower.arrayBounds.isElement(array, index, true))
			return;
		var called = HlCallLower.requireFunctionBySymbol(lower, native),
			result = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		requireElement(lower, row, false, called, result, block, instructions, registers, registerTypes);
		if (HlLoweringDecisions.hasValidity(body.valueType(array))) {
			var marked = HlSymbolLower.freshLabel(lower),
				view = valueArrayView(lower, array, instructions, registers, registerTypes),
				register = HlSymbolLower.requireRegister(lower, index, registers),
				written = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.GetMem, written, view.array,
				constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_PRESENT_OFFSET, instructions, registerTypes));
			instructions.emit(HlOp.JumpUnsignedLess, register, written, marked);
			instructions.emit(HlOp.JumpNotEqual, presenceBit(lower, register, view, instructions, registerTypes),
				constantRegister(lower, 0, instructions, registerTypes), marked);
			instructions.emitPool(HlOp.CallN, result, called, HlCallLower.operandRegisters(lower, row, 0, registers));
			instructions.emit(HlOp.Label, marked);
		}
		lower.arrayBounds.proveElement(array, index, true);
	}

	/** A register holding `value`, loaded where it is asked for. */
	static function constantRegister(lower:HlLower, value:Int, instructions:HlBodyBuilder,
			registerTypes:Array<Int>):Int {
		var register = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.LoadInt, register, HlSymbolLower.internInt(lower, value));
		return register;
	}

	/**
	 * The value array `array`'s header leads to, as raw memory, and its stride in bytes; null for a header that is no value
	 * array's. A header stays the header it is, and the value array it leads to keeps its identity as it grows, so this is
	 * resolved once per array value within a block (`valueArrayViews`): the value array itself, or a forwarding header's
	 * data (`__value_array_retype`).
	 */
	static function valueArrayView(lower:HlLower, array:IrValueId, instructions:HlBodyBuilder, registers:Array<Int>,
			registerTypes:Array<Int>):ValueArrayView {
		var known = lower.definedViews.get(array) ?? lower.valueArrayViews.get(array);
		if (known != null)
			return known;
		var view = resolveValueArrayView(lower, array, instructions, registers, registerTypes);
		lower.valueArrayViews.set(array, view);
		return view;
	}

	/**
	 * Resolves `array`'s view where the array value is defined (an argument or phi at its block's start, any other value
	 * right after its instruction), so it dominates every read of the value (`definedViews`).
	 */
	static function defineValueArrayView(lower:HlLower, array:IrValueId, instructions:HlBodyBuilder,
			registers:Array<Int>,
			registerTypes:Array<Int>):Void
		if (lower.hasViewedArrays && lower.viewedArrays.exists(array) && !lower.definedViews.exists(array))
			lower.definedViews.set(array, resolveValueArrayView(lower, array, instructions, registers, registerTypes));

	static function resolveValueArrayView(lower:HlLower, array:IrValueId, instructions:HlBodyBuilder,
			registers:Array<Int>,
			registerTypes:Array<Int>):ValueArrayView {
		var header = HlSymbolLower.requireRegister(lower, array, registers),
			view:ValueArrayView = {
				array: HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes),
				strideBytes: HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes)
			},
			actual = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
			actualPointer = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
			expectedPointer = HlSymbolLower.temporaryRegister(lower, IrType.RawPtr, registerTypes),
			forwarded = HlSymbolLower.freshLabel(lower),
			absent = HlSymbolLower.freshLabel(lower),
			resolved = HlSymbolLower.freshLabel(lower),
			strided = HlSymbolLower.freshLabel(lower);
		instructions.emit(HlOp.GetType, actual, header);
		instructions.emit(HlOp.UnsafeCast, actualPointer, actual);
		// As pointers: the VM compares type registers structurally, and every array header type is an array type.
		HlIntrinsicLower.runtimeTypePointer(lower, expectedPointer, HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE,
			instructions, registerTypes);
		instructions.emit(HlOp.JumpNotEqual, actualPointer, expectedPointer, forwarded);
		instructions.emit(HlOp.UnsafeCast, view.array, header);
		instructions.emit(HlOp.Jump, resolved);
		instructions.emit(HlOp.Label, forwarded);
		HlIntrinsicLower.runtimeTypePointer(lower, expectedPointer, HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE,
			instructions, registerTypes);
		instructions.emit(HlOp.JumpNotEqual, actualPointer, expectedPointer, absent);
		var raw = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes);
		instructions.emit(HlOp.UnsafeCast, raw, header);
		instructions.emit(HlOp.GetMem, view.array, raw,
			constantRegister(lower, HlLoweringDecisions.ARRAY_DATA_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.Jump, resolved);
		instructions.emit(HlOp.Label, absent);
		instructions.emit(HlOp.LoadNull, view.array);
		instructions.emit(HlOp.Label, resolved);
		instructions.emit(HlOp.JumpNull, view.array, strided);
		var strideBits = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
		instructions.emit(HlOp.GetMem, strideBits, view.array,
			constantRegister(lower, HlLoweringDecisions.VALUE_ARRAY_STRIDE_OFFSET, instructions, registerTypes));
		instructions.emit(HlOp.UnsignedShiftRight, view.strideBytes, strideBits,
			constantRegister(lower, 3, instructions, registerTypes));
		instructions.emit(HlOp.Label, strided);
		return view;
	}

	static function arrayStorageElement(array:IrType):IrType
		return switch array {
			case Array(element): element;
			default: throw new InternalError('Expected an array, got $array');
		};

	/** The HashLink register type an 8- or 16-bit array element is read and written through, or null for any other array. */
	static function narrowArrayStorage(lower:HlLower, array:IrType):Null<Int>
		return switch array {
			case Array(I8 | U8): HlSymbolLower.internNativeStorage(lower, I32, {size: 1, signed: false});
			case Array(I16 | U16): HlSymbolLower.internNativeStorage(lower, I32, {size: 2, signed: false});
			default: null;
		};

	static function rawArrayShift(array:IrType):Null<Int>
		return switch array {
			case Array(I32): 2;
			case Array(F64): 3;
			default: null;
		};

	/**
	 * A proven in-bounds read of any non-narrow array element (`I32`, `F64`, `F32`, `I64`, `Bool`, object, structure,
	 * `Dyn`, `Nullable`, enum, etc.): `RefData` -> `RefOffset` -> `Unref` with no intervening safepoint, skipping
	 * `OGetArray`'s runtime bounds check on both x86-64 and ARM64 JITs.
	 */
	static function lowerUncheckedArrayRead(lower:HlLower, array:IrValueId, index:IrValueId, destination:Int,
			elementType:IrType, instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var arrayRegister = HlSymbolLower.requireRegister(lower, array, registers),
			indexRegister = HlSymbolLower.requireRegister(lower, index, registers);
		var slot = HlSymbolLower.temporaryRegisterType(lower, HlSymbolLower.internReference(lower, elementType),
			registerTypes);
		instructions.emit(HlOp.RefData, slot, arrayRegister);
		instructions.emit(HlOp.RefOffset, slot, slot, indexRegister);
		instructions.emit(HlOp.Unref, destination, slot);
		lower.arrayBounds.prove(array, index);
	}

	/**
	 * A proven in-bounds write of any non-narrow array element: `RefData` -> `RefOffset` -> `Setref` with no
	 * intervening safepoint. `OSetref` emits the collector's write barrier (`emit_managed_store`) for reference types
	 * and a plain store for scalars, skipping `OSetArray`'s runtime bounds check on both x86-64 and ARM64.
	 */
	static function lowerUncheckedArrayWrite(lower:HlLower, array:IrValueId, index:IrValueId, source:Int,
			elementType:IrType, instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var arrayRegister = HlSymbolLower.requireRegister(lower, array, registers),
			indexRegister = HlSymbolLower.requireRegister(lower, index, registers);
		var slot = HlSymbolLower.temporaryRegisterType(lower, HlSymbolLower.internReference(lower, elementType),
			registerTypes);
		instructions.emit(HlOp.RefData, slot, arrayRegister);
		instructions.emit(HlOp.RefOffset, slot, slot, indexRegister);
		instructions.emit(HlOp.Setref, slot, source);
		lower.arrayBounds.prove(array, index);
	}

	/**
	 * An Int or Float array write: an unchecked write (proved by BCE or an earlier in-block access with nothing that may
	 * shrink the array in between) skips the bounds test via `RefData` + `SetMem`; a checked write emits `OSetArray`
	 * (whose x86-64 JIT fuses the unsigned bounds check via `OJitArrayCheck` and never lengthens the array, ADR 0031)
	 * and proves the `(array, index)` pair for subsequent writes in the same block.
	 */
	static function lowerRawArrayWrite(lower:HlLower, array:IrValueId, index:IrValueId, source:Int, unchecked:Bool,
			instructions:HlBodyBuilder, registers:Array<Int>, registerTypes:Array<Int>):Void {
		var body = lower.requireBody();
		var arrayType = body.valueType(array), elementShift = rawArrayShift(arrayType);
		if (elementShift == null)
			throw new InternalError("Inline array access requires an Int or Float array");
		var arrayRegister = HlSymbolLower.requireRegister(lower, array, registers),
			indexRegister = HlSymbolLower.requireRegister(lower, index, registers);
		if (unchecked)
			lower.arrayBounds.prove(array, index);
		else if (!lower.arrayBounds.isProven(array, index)) {
			instructions.emit(HlOp.ArraySet, arrayRegister, indexRegister, source);
			lower.arrayBounds.prove(array, index);
			return;
		}
		var key = lower.arrayBounds.pair(array, index), offset = lower.elementOffsets.get(key);
		if (offset == null) {
			var shift = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			offset = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
			instructions.emit(HlOp.LoadInt, shift, HlSymbolLower.internInt(lower, elementShift));
			instructions.emit(HlOp.ShiftLeft, offset, indexRegister, shift);
			lower.elementOffsets.set(key, offset);
		}
		var data = HlSymbolLower.temporaryRegister(lower, IrType.Bytes, registerTypes);
		instructions.emit(HlOp.RefData, data, arrayRegister);
		instructions.emit(HlOp.SetMem, data, offset, source);
	}
}

/** The call an element's check makes when it fails: the row checked, the native it calls and the register for what that gives. */
typedef ElementFailure = {
	final label:Int;
	final row:Int;
	final native:Int;
	final result:Int;
}

/** A value array as raw memory (null for a header that is no value array's) and its stride in bytes. */
typedef ValueArrayView = {
	final array:Int;
	final strideBytes:Int;
}
