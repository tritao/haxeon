package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmTypes.WasmFieldType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;

/**
 * Makes a Wasm GC object with its fields in one `struct.new`. Lowering makes the object with every field at its default and
 * then writes the fields one by one, naming the object and the field's type and index each time:
 *
 *     struct.new_default $T; local.set $o; (local.get $o; <value>; struct.set $T i)*
 *
 * becomes the values, in order, then `struct.new $T; local.set $o`, with a default where a field had no write. Besides the
 * bytes, the engine skips writing the defaults, and the null check and write barrier of each `struct.set`.
 *
 * Nothing else has the object while its fields are written, as only those writes read its local, so when it is made cannot be
 * seen. Each value is computed where it was, and stays on the stack, but for constants written first (the type id): they
 * move down past instructions that take values from under the object. The fields must be written in their order.
 *
 * A run may cross calls, so that an object is made after the objects its constructor arguments build rather than held
 * across them. A call that throws then leaves the object unmade and the local as it was, which only this function could
 * see: inside the protected body of a `try` a call ends the run, since its handler, or what follows it, may read the local.
 */
class WasmStructInitialization {
	/**
	 * Rewrites every such run in the body of `scratch`; false when there is none. The callbacks are those of
	 * `WasmOptimizer.stackEffect`.
	 */
	public static function fold(scratch:WasmBodyScratch, functionType:(Int) -> WasmFunctionType,
			@:escaping structFields:(Int) -> Null<Array<WasmFieldType>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>):Bool {
		var body = scratch.body, changed = false, copied = 0, index = 0;
		var next = scratch.clearNext();
		// Per open block, whether it protects its body with a handler; `guards` counts those that do. Runs hold no blocks.
		var blocks:Array<Bool> = [], guards = 0;
		while (index + 1 < body.length) {
			switch body[index] {
				case Try(_) | TryTable(_, _):
					blocks.push(true);
					guards++;
				case Block(_) | Loop(_) | If(_):
					blocks.push(false);
				case Catch(_) if (blocks.length > 0 && blocks[blocks.length - 1]):
					blocks[blocks.length - 1] = false;
					guards--;
				case End:
					if (blocks.pop() == true)
						guards--;
				case StructNewDefault(type):
					var fields = structFields(type),
						local = switch body[index + 1] {
							case LocalSet(local) | LocalTee(local): local;
							default: -1;
						};
					if (fields != null && local >= 0) {
						var end = findRun(scratch, index, type, local, fields, functionType, structFields,
							callIndirectType, guards > 0);
						if (end >= 0) {
							for (position in copied...index)
								next.push(body[position]);
							emitRun(scratch, next, index, end, type, local, fields, structFields);
							copied = end;
							index = end;
							changed = true;
							continue;
						}
					}
				default:
			}
			index++;
		}
		if (!changed)
			return false;
		for (position in copied...body.length)
			next.push(body[position]);
		scratch.swap();
		return true;
	}

	/**
	 * Where the run that starts with the `struct.new_default` at `start` ends, or -1 when folding it saves nothing. `scratch.frames`
	 * then holds, for each field written, the position of the read of the object (-1 for the one `local.tee` left) and of the write;
	 * its last entry is how many of those come before the last instruction that takes a value from under the object.
	 */
	static function findRun(scratch:WasmBodyScratch, start:Int, type:Int, local:Int, fields:Array<WasmFieldType>,
			functionType:(Int) -> WasmFunctionType, @:escaping structFields:(Int) -> Null<Array<WasmFieldType>>,
			callIndirectType:Null<(Int) -> Null<WasmFunctionType>>, guarded:Bool):Int {
		var body = scratch.body,
			writes = scratch.frames,
			position = start + 2,
			end = -1,
			lastField = -1,
			saved = 0,
			// The object is under the value being computed; outside of that the stack is as `start` found it.
			holding = body[start + 1].match(LocalTee(_)),
			objectRead = -1,
			height = holding ? 1 : 0,
			// Whether every value so far is a constant, and how many entries of `writes` are to move down.
			constants = true,
			delayed = 0;
		writes.truncate(0);
		while (position < body.length) {
			var instruction = body[position];
			switch instruction {
				case LocalGet(read) if (read == local):
					if (holding || height != 0)
						break;
					holding = true;
					objectRead = position;
					height = 1;
					position++;
					continue;
				case LocalSet(written) | LocalTee(written) if (written == local):
					break;
				case Call(_) | CallIndirect(_) if (guarded):
					break;
				case StructSet(written, field) if (written == type && holding && height == 2):
					if (field <= lastField)
						break;
					for (skipped in lastField + 1...field)
						saved -= defaultSize(fields[skipped]);
					saved += (objectRead < 0 ? 0 : 2) + (type < 128 ? 4 : 5);
					lastField = field;
					constants = constants && isConstant(body[position - 1])
						&& position - 2 == (objectRead < 0 ? start + 1 : objectRead);
					writes.push(objectRead);
					writes.push(position);
					holding = false;
					height = 0;
					position++;
					end = position;
					continue;
				default:
			}
			var change = WasmOptimizer.stackEffect(instruction, functionType, structFields, callIndirectType);
			if (change < 0)
				break;
			height -= change >> 8;
			if (height < 0 && constants && !holding) {
				height = 0;
				delayed = writes.length;
			} else if (height < (holding ? 1 : 0))
				break;
			else
				height += change & 0xff;
			position++;
		}
		if (end < 0)
			return -1;
		// One after the last write moved nothing.
		writes.push(delayed == writes.length ? 0 : delayed);
		for (skipped in lastField + 1...fields.length)
			saved -= defaultSize(fields[skipped]);
		return saved > 0 ? end : -1;
	}

	static function emitRun(scratch:WasmBodyScratch, next:Array<WasmInstruction>, start:Int, end:Int, type:Int,
			local:Int, fields:Array<WasmFieldType>, structFields:(Int) -> Null<Array<WasmFieldType>>):Void {
		var body = scratch.body,
			writes = scratch.frames,
			delayed = writes[writes.length - 1],
			write = 0,
			field = 0,
			position = start + 2;
		if (delayed > 0) {
			// Up to the read of the object for the first value that stays: what is not one of the constants' writes, then those.
			while (position < writes[delayed]) {
				if (write < delayed && position == (writes[write] < 0 ? start + 2 : writes[write])) {
					position = writes[write + 1] + 1;
					write += 2;
				} else
					next.push(body[position++]);
			}
			var constant = 0;
			while (constant < delayed) {
				var at = writes[constant + 1];
				field = defaultsBefore(scratch, next, body[at], field, fields, structFields);
				next.push(body[at - 1]);
				constant += 2;
			}
		} else if (writes[0] < 0)
			field = defaultsBefore(scratch, next, body[writes[1]], field, fields, structFields);
		for (position in position...end) {
			if (position == writes[write]) {
				field = defaultsBefore(scratch, next, body[writes[write + 1]], field, fields, structFields);
				continue;
			}
			if (position == writes[write + 1]) {
				write += 2;
				continue;
			}
			next.push(body[position]);
		}
		while (field < fields.length)
			next.push(defaultOf(scratch, fields[field++], structFields));
		next.push(scratch.structNew(type));
		next.push(scratch.localSet(local));
	}

	static function isConstant(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_): true;
			default: false;
		};

	/** Pushes the default of each field from `field` to the one `write` writes; the field after that one. */
	static function defaultsBefore(scratch:WasmBodyScratch, next:Array<WasmInstruction>, write:WasmInstruction,
			field:Int,
			fields:Array<WasmFieldType>, structFields:(Int) -> Null<Array<WasmFieldType>>):Int {
		var written = switch write {
			case StructSet(_, index): index;
			default: field;
		};
		while (field < written)
			next.push(defaultOf(scratch, fields[field++], structFields));
		return written + 1;
	}

	static function defaultOf(scratch:WasmBodyScratch, field:WasmFieldType,
			structFields:(Int) -> Null<Array<WasmFieldType>>):WasmInstruction
		return switch field.type {
			case I8 | I16 | Value(I32): scratch.zeroI32;
			case Value(I64): scratch.zeroI64;
			case Value(F32): scratch.zeroF32;
			case Value(F64): scratch.zeroF64;
			case Value(Ref(type)):
				switch type.heap {
					case Any | Eq | Struct | Array | None: scratch.nullNone;
					case Type(index) if (structFields(index) != null): scratch.nullNone;
					case heap: RefNull(heap);
				}
		};

	/** The encoded size of `defaultOf`. */
	static function defaultSize(field:WasmFieldType):Int
		return switch field.type {
			case Value(F32): 5;
			case Value(F64): 9;
			default: 2;
		};
}
