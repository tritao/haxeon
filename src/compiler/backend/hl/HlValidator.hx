package compiler.backend.hl;

import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlType.HlValueKind;
import compiler.core.InternalError;
import std.memory.Arena;

/**
 * What of a module is new since one already validated whose tables it extends, with its functions in the same places
 * (`HlSectionWriter.continues`): the types and globals from `types` and `globals` on, and the functions at the positions `changed`
 * names. Every other entry, function index and native is the validated module's.
 */
typedef HlValidatedPrefix = {
	final types:Int;
	final globals:Int;
	final changed:Null<Array<Int>>;

	/** The types among the first `types` that are defined otherwise than in the module validated before. */
	final redefined:Array<Int>;
}

/** Validates an in-memory HashLink module before serialization. */
class HlValidator {
	/** Validates `code`, or with `since`, what it adds to a module validated before; `checkReuse` validates all of it. */
	public static function validate(code:HlCode, ?cache:HlValidationMarks, checkReuse:Bool = false,
			?since:HlValidatedPrefix, ?knownSnapshots:Map<Int, Bool>, allowSkipped:Bool = false):Void {
		if (code.types.length == 0)
			throw new InternalError("HL module has no types");
		var known = checkReuse && !allowSkipped ? null : since;
		for (index in (known == null ? 0 : known.types)...code.types.length)
			validateType(code, index);
		if (known != null)
			for (index in known.redefined)
				validateType(code, index);
		for (global in (known == null ? 0 : known.globals)...code.globals.length)
			requireType(code, code.globals[global], "global");
		validateFunctions(code, cache, known == null ? null : known.changed, allowSkipped);
		validateDebug(code, cache, checkReuse, knownSnapshots);
	}

	static function validateType(code:HlCode, index:Int):Void {
		switch code.types[index] {
			case EnumTag(boxedType, cacheGlobals):
				requireType(code, boxedType, "enum tag boxed type");
				switch code.types[boxedType] {
					case Enum(_, _, constructors):
						if (constructors.length != cacheGlobals.length)
							throw new InternalError("Enum tag case count mismatch");
						for (i in 0...constructors.length) {
							var global = cacheGlobals[i];
							if (constructors[i].params.length != 0 || global < 0 || global >= code.globals.length
								|| code.globals[global] != boxedType)
								throw new InternalError("Invalid enum tag case global");
						}
					default: throw new InternalError("Enum tag requires a boxed enum descriptor");
				}
			case Flavored(kind, value):
				if (!((kind == HlType.Ui8 || kind == HlType.Ui16) && value == HlValueKind.Signed)
					&& !((kind == HlType.I32 || kind == HlType.I64) && value == HlValueKind.Unsigned))
					throw new InternalError('Invalid flavored HashLink type $kind ($value)');
			case Simple(kind):
				if (kind == HlType.Ref || kind == HlType.Null || kind == HlType.Packed || kind == HlType.EnumTag)
					throw new InternalError('HashLink type $kind requires a parameter');
			case Parameterized(kind, parameter):
				if (kind != HlType.Ref && kind != HlType.Null && kind != HlType.Packed)
					throw new InternalError('Unsupported parameterized HashLink type $kind');
				requireType(code, parameter, "parameterized type argument");
			case Abstract(name):
				requireString(code, name, "abstract name");
			case Enum(name, global, constructors):
				requireString(code, name, "enum name");
				if (global < 0)
					throw new InternalError('Invalid enum global $global');
				for (constructor in constructors) {
					requireString(code, constructor.name, "enum constructor name");
					for (param in constructor.params)
						requireType(code, param, "enum constructor parameter");
				}
			case Function(arguments, result), Method(arguments, result):
				for (argument in arguments)
					requireType(code, argument, "function type argument");
				requireType(code, result, "function type result");
			case Object(name, base, global, fields, methods, _, _, _):
				requireString(code, name, "object name");
				if (base >= 0)
					requireType(code, base, "object base");
				if (global > code.globals.length && global != 0)
					throw new InternalError('Invalid object global $global');
				for (field in fields) {
					requireString(code, field.name, "object field name");
					requireType(code, field.type, "object field type");
				}
				for (method in methods) {
					requireString(code, method.name, "object method name");
					requireFunctionIndex(code, method.functionIndex, "object method");
					if (method.prototype < 0 && method.prototype != HlCode.TYPED_METHOD_PROTOTYPE)
						throw new InternalError('Invalid object method prototype ${method.prototype}');
					if (method.prototype == HlCode.TYPED_METHOD_PROTOTYPE
						&& !code.strings[method.name].startsWith("$typed-method:"))
						throw new InternalError("Invalid private typed method key");
				}
			case Structure(name, global, fields, methods, _, _):
				requireString(code, name, "structure name");
				if (global > code.globals.length && global != 0)
					throw new InternalError('Invalid structure global $global');
				for (field in fields) {
					requireString(code, field.name, "structure field name");
					requireType(code, field.type, "structure field type");
				}
				for (method in methods) {
					requireString(code, method.name, "structure method name");
					requireFunctionIndex(code, method.functionIndex, "structure method");
					if (method.prototype < 0)
						throw new InternalError('Invalid structure method prototype ${method.prototype}');
				}
			case Virtual(name, fields):
				requireString(code, name, "virtual identity");
				for (field in fields) {
					requireString(code, field.name, "virtual field name");
					requireType(code, field.type, "virtual field type");
				}
		}
	}

	/** The function indices, and the code of the functions at `positions`, or of every function. */
	static function validateFunctions(code:HlCode, cache:Null<HlValidationMarks>, positions:Null<Array<Int>>,
			allowSkipped:Bool = false):Void {
		// Indices are dense, so which are taken is an array by index, not a map.
		var functionIndices:Array<Bool> = [];
		functionIndices.resize(code.natives.length + code.functions.length);
		for (native in code.natives) {
			requireType(code, native.type, 'native', native.functionIndex);
			requireString(code, native.library, 'native library');
			requireString(code, native.name, 'native name');
			addFunctionIndex(functionIndices, native.functionIndex);
		}
		// A sectioned build's functions keep the indices of the builds that lowered them: each is checked with this module's.
		var relocations = code.relocations;
		for (position in 0...code.functions.length) {
			var fn = code.functions[position],
				type = relocations == null ? fn.type : relocations.functionTypes[position],
				index = relocations == null ? fn.functionIndex : relocations.functionIndices[position];
			if (!allowSkipped || type >= 0)
				requireType(code, type, 'function', index);
			addFunctionIndex(functionIndices, index);
		}
		var count = positions != null ? positions.length : code.functions.length;
		var threads = count >= 64 ? validatorThreads() : 1;
		if (threads > 1) {
			compiler.core.Parallel.forEachWith(count, threads, () -> {
				remap: relocations == null ? null : new compiler.backend.hl.incremental.HlSymbolRequest.HlRemap(),
				labels: new HlLabelTable(),
				arena: new Arena()
			}, (index, state) -> {
				var pos = positions;
				var position = pos != null ? pos[index] : index;
				validateFunction(code, position, cache, functionIndices, state.remap, state.labels, state.arena);
			});
		} else {
			var remap = relocations == null ? null : new compiler.backend.hl.incremental.HlSymbolRequest.HlRemap(),
				labels = new HlLabelTable(),
				arena = new Arena();
			if (positions != null) {
				for (position in positions)
					validateFunction(code, position, cache, functionIndices, remap, labels, arena);
			} else {
				for (position in 0...code.functions.length)
					validateFunction(code, position, cache, functionIndices, remap, labels, arena);
			}
		}
		if (!isFunctionIndex(functionIndices, code.entryPoint))
			throw new InternalError('Entry point ${code.entryPoint} is not a function');
	}

	static function validatorThreads():Int
		return compiler.core.Parallel.configuredThreads("HAXEON_IR_THREADS");

	/**
	 * Validates the code of the function at `position`, unless `cache` marked it validated. `labels` and `arena` are the
	 * calling thread's scratch, reused from function to function.
	 */
	static function validateFunction(code:HlCode, position:Int, cache:Null<HlValidationMarks>,
			functionIndices:Array<Bool>, remap:Null<compiler.backend.hl.incremental.HlSymbolRequest.HlRemap>,
			labels:HlLabelTable, arena:Arena):Void {
		var kept = code.functions[position], relocations = code.relocations;
		if (cache != null && kept.validated)
			return;
		var fn = relocations == null || remap == null ? kept : relocations.materialize(position, remap);
		var locs = fn.debugLocations;
		if (locs.length != 0 && locs.length != fn.body.length)
			throw new InternalError('Debug location count does not match opcodes in function ${fn.functionIndex}');
		for (location in locs)
			if (location.anchor < 0 || location.line < 0)
				throw new InternalError('Invalid debug location in function ${fn.functionIndex}');
		for (registerType in fn.registers)
			requireType(code, registerType, 'register in function', fn.functionIndex);
		validateInstructions(code, fn, functionIndices, labels, arena);
		if (cache != null)
			kept.validated = true;
	}

	static function validateDebug(code:HlCode, cache:Null<HlValidationMarks>, checkReuse:Bool,
			?knownSnapshots:Map<Int, Bool>):Void {
		var debugSections:Map<String, Bool> = [];
		for (section in code.debugSections) {
			if (section.kind <= 0 || section.version <= 0 || section.flags < 0
				|| section.flags & HlWriter.COMPRESSED != 0
				|| !section.hasPayload())
				throw new InternalError("Invalid HLB debug section");
			var key = section.kind + ":" + section.version;
			if (debugSections.exists(key))
				throw new InternalError('Duplicate HLB debug section $key');
			debugSections.set(key, true);
		}
		validateSnapshots(code.sourceSnapshots, cache, checkReuse, knownSnapshots);
		if (code.sourceSnapshots.length > 0) {
			// Both sides come from the same model in the same process, so comparing the encodings repeats the encoding of every source
			// snapshot twice per build for nothing; it is a consistency check, kept for a compile that checks its reuse.
			var checking = checkReuse,
				encoded = checking ? HlWriter.encodeSourceSnapshots(code.sourceSnapshots) : null,
				found = false;
			for (section in code.debugSections)
				if (section.kind == HlWriter.SOURCE_SNAPSHOTS && section.version == 1) {
					if (encoded != null && section.payload.compare(encoded) != 0)
						throw new InternalError("HLB source snapshot section does not match its model");
					found = true;
				}
			if (!found)
				throw new InternalError("Missing HLB source snapshot section");
		}
	}

	/**
	 * Each snapshot's content hashes to its hash, which is its alone. With the list last checked and this one in order of hash,
	 * as a compiled module's are, one pass over both finds the contents already checked.
	 */
	static function validateSnapshots(snapshots:Array<HlCode.HlSourceSnapshot>, cache:Null<HlValidationMarks>,
			checkReuse:Bool, knownSnapshots:Null<Map<Int, Bool>>):Void {
		var ordered = true;
		for (index in 1...snapshots.length)
			if (snapshots[index].sourceHash <= snapshots[index - 1].sourceHash) {
				ordered = false;
				break;
			}
		if (!ordered) {
			var seen:Map<Int, Bool> = [];
			for (snapshot in snapshots) {
				if (seen.exists(snapshot.sourceHash))
					throw new InternalError("Invalid source snapshot");
				seen.set(snapshot.sourceHash, true);
			}
		}
		var checked = cache == null || checkReuse || !ordered ? null : cache.snapshots, at = 0;
		for (snapshot in snapshots) {
			var hash = snapshot.sourceHash;
			if (hash == 0)
				throw new InternalError("Invalid source snapshot");
			if (knownSnapshots != null && knownSnapshots.exists(hash))
				continue;
			if (checked != null) {
				while (at < checked.length && checked[at].sourceHash < hash)
					at++;
				if (at < checked.length) {
					var before = checked[at];
					if (before == snapshot || (before.sourceHash == hash && before.content == snapshot.content))
						continue;
				}
			}
			if (hashBytes(snapshot.content) != hash)
				throw new InternalError("Invalid source snapshot");
		}
		if (cache != null)
			cache.snapshots = snapshots;
	}

	static function hashBytes(bytes:std.bytes.Bytes):Int {
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...bytes.length)
			hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	static function addFunctionIndex(indices:Array<Bool>, index:Int):Void {
		if (index < 0)
			throw new InternalError('Negative function index $index');
		if (isFunctionIndex(indices, index))
			throw new InternalError('Duplicate function index $index');
		if (index >= indices.length)
			indices.resize(index + 1);
		indices[index] = true;
	}

	static inline function isFunctionIndex(indices:Array<Bool>, index:Int):Bool
		return index >= 0 && index < indices.length && indices[index];

	static function validateInstructions(code:HlCode, fn:HlFunction, functionIndices:Array<Bool>,
			labels:HlLabelTable, arena:Arena):Void {
		labels.fill(fn);
		var body = fn.body;
		for (position in 0...body.length) {
			var op = body.opcode(position),
				f0 = body.argA(position),
				f1 = body.argB(position),
				f2 = body.argC(position),
				f3 = body.argD(position);
			switch op {
				case HlOp.Move | HlOp.ToDyn | HlOp.GetType | HlOp.GetTID | HlOp.ToSFloat | HlOp.ToUFloat | HlOp.ToInt
					| HlOp.SafeCast | HlOp.UnsafeCast | HlOp.Ref | HlOp.Unref | HlOp.Setref
					| HlOp.ArraySize | HlOp.RefData | HlOp.EnumIndex | HlOp.Neg | HlOp.Not:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
				case HlOp.LoadInt:
					requireRegister(fn, f0);
					if (f1 < 0 || f1 >= code.ints.length)
						throw new InternalError('Invalid integer constant $f1 in function ${fn.functionIndex}');
				case HlOp.LoadFloat:
					requireRegister(fn, f0);
					if (f1 < 0 || f1 >= code.floats.length)
						throw new InternalError('Invalid float constant $f1 in function ${fn.functionIndex}');
				case HlOp.LoadString:
					requireRegister(fn, f0);
					requireString(code, f1, 'function', fn.functionIndex);
				case HlOp.LoadBool | HlOp.LoadNull | HlOp.EndTrap | HlOp.Return | HlOp.NullCheck | HlOp.Throw
					| HlOp.Rethrow | HlOp.Incr | HlOp.Decr:
					requireRegister(fn, f0);
				case HlOp.LoadType:
					requireRegister(fn, f0);
					requireType(code, f1, 'type literal in function', fn.functionIndex);
				case HlOp.StackArea:
					requireRegister(fn, f0);
					if (f1 <= 0)
						throw new InternalError('Invalid stack area size $f1');
				case HlOp.RefOffset | HlOp.Add | HlOp.Sub | HlOp.Mul | HlOp.Div | HlOp.Mod | HlOp.BitAnd | HlOp.BitXor
					| HlOp.BitOr | HlOp.ShiftLeft | HlOp.ShiftRight | HlOp.UnsignedShiftRight | HlOp.UnsignedDiv
					| HlOp.UnsignedMod | HlOp.ArrayGet | HlOp.ArraySet | HlOp.ArrayGetUnchecked | HlOp.ArraySetUnchecked
					| HlOp.GetI8 | HlOp.GetI16 | HlOp.GetMem
					| HlOp.SetI8 | HlOp.SetI16 | HlOp.SetMem:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					requireRegister(fn, f2);
				case HlOp.Select:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					requireRegister(fn, f2);
					requireRegister(fn, f3);
				case HlOp.FloatUnary:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					if (f2 < 0 || f2 > 5)
						throw new InternalError('Invalid FloatUnary op $f2 in function ${fn.functionIndex}');
				case HlOp.SpanGet:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					requireRegister(fn, f2);
					if (f3 < 0 || f3 > 4)
						throw new InternalError('Invalid SpanGet kind $f3 in function ${fn.functionIndex}');
				case HlOp.BitCast:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					var dstKind = scalarKind(code.types[fn.registers[f0]]),
						srcKind = scalarKind(code.types[fn.registers[f1]]);
					var valid = (dstKind == HlType.F64 && srcKind == HlType.I64)
						|| (dstKind == HlType.I64 && srcKind == HlType.F64)
						|| (dstKind == HlType.F32 && srcKind == HlType.I32)
						|| (dstKind == HlType.I32 && srcKind == HlType.F32);
					if (!valid)
						throw new InternalError('Invalid BitCast from register type $srcKind to $dstKind in function ${fn.functionIndex}');
				case HlOp.AllocArray:
					requireRegister(fn, f0);
					requireType(code, f1, 'AllocArray element type in function', fn.functionIndex);
					requireRegister(fn, f2);
					if (scalarKind(code.types[fn.registers[f0]]) != HlType.Array)
						throw new InternalError('AllocArray destination register $f0 must be an array in function ${fn.functionIndex}');
					if (scalarKind(code.types[fn.registers[f2]]) != HlType.I32)
						throw new InternalError('AllocArray length register $f2 must be I32 in function ${fn.functionIndex}');
				case HlOp.Trap:
					requireRegister(fn, f0);
					if (!labels.exists(f1))
						throw new InternalError('Unknown label $f1 in function ${fn.functionIndex}');
				case HlOp.GlobalGet:
					requireRegister(fn, f0);
					requireGlobal(code, f1, 'function', fn.functionIndex);
				case HlOp.GlobalSet:
					requireGlobal(code, f0, 'function', fn.functionIndex);
					requireRegister(fn, f1);
				case HlOp.Call0 | HlOp.StaticClosure:
					requireRegister(fn, f0);
					requireCallable(functionIndices, f1, fn.functionIndex);
				case HlOp.Call1 | HlOp.InstanceClosure:
					requireRegister(fn, f0);
					requireRegister(fn, f2);
					requireCallable(functionIndices, f1, fn.functionIndex);
				case HlOp.Call2:
					requireRegister(fn, f0);
					requireRegister(fn, f2);
					requireRegister(fn, f3);
					requireCallable(functionIndices, f1, fn.functionIndex);
				case HlOp.CallN:
					requireRegister(fn, f0);
					requireCallable(functionIndices, f1, fn.functionIndex);
					for (offset in 0...f3)
						requireRegister(fn, body.pool[f2 + offset]);
				case HlOp.CallClosure:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					for (offset in 0...f3)
						requireRegister(fn, body.pool[f2 + offset]);
				case HlOp.CallMethod:
					requireRegister(fn, f0);
					if (f1 < 0)
						throw new InternalError('Invalid object method $f1 in function ${fn.functionIndex}');
					for (offset in 0...f3)
						requireRegister(fn, body.pool[f2 + offset]);
				case HlOp.StructGet | HlOp.StructSet:
					var record = body.poolAt(position, 1), field = body.poolAt(position, 2);
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					requireCallable(functionIndices, body.poolAt(position, 0), fn.functionIndex);
					requireType(code, record, 'function', fn.functionIndex);
					requireGlobal(code, body.poolAt(position, 3), 'function', fn.functionIndex);
					// The VM moves the field between the record and the register as the field's type, in place and through the
					// reader or writer alike: the register must have it.
					var fieldType = classFieldType(code, record, field),
						register = op == HlOp.StructGet ? f0 : f1;
					if (fieldType == null)
						throw new InternalError('Invalid structure field $field of type $record in function ${fn.functionIndex}');
					if (fn.registers[register] != fieldType)
						throw new InternalError('Structure field $field of type $record is type $fieldType, register $register type '
							+ '${fn.registers[register]}, in function ${fn.functionIndex}');
				case HlOp.New:
					requireRegister(fn, f0);
					requireType(code, f1, 'object allocation in function', fn.functionIndex);
				case HlOp.FieldGet:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					if (f2 < 0)
						throw new InternalError('Invalid object field $f2 in function ${fn.functionIndex}');
				case HlOp.DynGet:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					requireString(code, f2, 'function', fn.functionIndex);
				case HlOp.FieldSet:
					requireRegister(fn, f0);
					requireRegister(fn, f2);
					if (f1 < 0)
						throw new InternalError('Invalid object field $f1 in function ${fn.functionIndex}');
				case HlOp.MakeEnum:
					requireRegister(fn, f0);
					if (f1 < 0)
						throw new InternalError('Invalid enum constructor $f1 in function ${fn.functionIndex}');
					for (offset in 0...f3)
						requireRegister(fn, body.pool[f2 + offset]);
				case HlOp.EnumField:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					if (f2 < 0 || f3 < 0)
						throw new InternalError('Invalid enum field $f2.$f3 in function ${fn.functionIndex}');
				case HlOp.JumpSignedLessOrEqual | HlOp.JumpSignedLess | HlOp.JumpUnsignedLess | HlOp.JumpEqual
					| HlOp.JumpNotEqual | HlOp.JumpNotLess | HlOp.JumpNotGreaterOrEqual | HlOp.JumpSignedGreaterOrEqual
					| HlOp.JumpSignedGreater | HlOp.JumpUnsignedGreaterOrEqual:
					requireRegister(fn, f0);
					requireRegister(fn, f1);
					if (!labels.exists(f2))
						throw new InternalError('Unknown label $f2 in function ${fn.functionIndex}');
				case HlOp.JumpNull | HlOp.JumpNotNull | HlOp.JumpTrue | HlOp.JumpFalse:
					requireRegister(fn, f0);
					if (!labels.exists(f1))
						throw new InternalError('Unknown label $f1 in function ${fn.functionIndex}');
				case HlOp.Jump:
					if (!labels.exists(f0))
						throw new InternalError('Unknown label $f0 in function ${fn.functionIndex}');
				case HlOp.Switch:
					requireRegister(fn, f0);
					if (f3 == 0)
						throw new InternalError('Empty switch in function ${fn.functionIndex}');
					for (offset in 0...f3) {
						var target = body.pool[f2 + offset];
						if (!labels.exists(target))
							throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
						if (labels.get(target) <= position)
							throw new InternalError('Switch target $target is not after the switch in function ${fn.functionIndex}');
					}
				case HlOp.Label:
				default:
					throw new InternalError('Unknown HlOp $op in function ${fn.functionIndex}');
			}
		}
		validateTrapRegions(fn, labels, arena);
	}

	/**
	 * The HashLink JIT takes a trap to be active from its `Trap` to its handler in instruction order: it keeps the registers a
	 * try writes for the catch while it emits that range, and pops the trap when it reaches the handler. So every instruction
	 * that can run while a trap is active lies between the two. This walks what runs from each `Trap` until the `EndTrap` that
	 * closes it (inner traps counted; an inner handler runs with the outer trap still active). The fork's loader checks the
	 * same (`hl_validate_trap_regions` in vendor/hashlink/src/code.c).
	 */
	static function validateTrapRegions(fn:HlFunction, labels:HlLabelTable, arena:Arena):Void {
		var body = fn.body;
		for (position in 0...body.length)
			if (body.opcode(position) == HlOp.Trap) {
				var target = body.argB(position), handler = labelPosition(fn, labels, target);
				if (handler <= position)
					throw new InternalError('Trap handler $target is not after its trap in function ${fn.functionIndex}');
				// Only the instructions between the trap and its handler may be reached: one slot each for the trap depth it
				// was reached at (-1 until then), and for its turn on the work stack, which holds each one once.
				arena.reset();
				var span = handler - position - 1, depthAt = arena.alloc<Int>(span), work = arena.alloc<Int>(span);
				depthAt.fill(-1);
				var top = reach(fn, position, handler, depthAt, work, 0, position + 1, 0);
				while (top > 0) {
					var at = work.get(--top), depth = depthAt.get(at - position - 1);
					switch body.opcode(at) {
						case HlOp.Return | HlOp.Throw | HlOp.Rethrow:
						case HlOp.Jump:
							top = reach(fn, position, handler, depthAt, work, top,
								labelPosition(fn, labels, body.argA(at)),
								depth);
						case HlOp.Trap:
							top = reach(fn, position, handler, depthAt, work, top,
								labelPosition(fn, labels, body.argB(at)),
								depth);
							top = reach(fn, position, handler, depthAt, work, top, at + 1, depth + 1);
						case HlOp.EndTrap:
							if (depth > 0)
								top = reach(fn, position, handler, depthAt, work, top, at + 1, depth - 1);
						case HlOp.Switch:
							var start = body.poolStart(at), count = body.poolCount(at);
							for (offset in 0...count)
								top = reach(fn, position, handler, depthAt, work, top,
									labelPosition(fn, labels, body.pool[start + offset]), depth);
							top = reach(fn, position, handler, depthAt, work, top, at + 1, depth);
						default:
							var next = HlWriter.jumpTargetAt(body, at);
							if (next >= 0)
								top = reach(fn, position, handler, depthAt, work, top, labelPosition(fn, labels, next),
									depth);
							top = reach(fn, position, handler, depthAt, work, top, at + 1, depth);
					}
				}
			}
	}

	/** The position of label `target` in `fn`, which must have it. */
	static function labelPosition(fn:HlFunction, labels:HlLabelTable, target:Int):Int {
		var at = labels.get(target);
		if (at < 0)
			throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
		return at;
	}

	/**
	 * Notes that the walk from the trap at `trap`, whose handler is at `handler`, reaches `at` with `depth` inner traps open,
	 * and pushes it on `work` above its `top` the first time; returns the new top. Throws when `at` is not between the two.
	 */
	static function reach(fn:HlFunction, trap:Int, handler:Int, depthAt:ArenaSlice<Int>, work:ArenaSlice<Int>, top:Int,
			at:Int,
			depth:Int):Int {
		if (at <= trap || at >= handler)
			throw new InternalError('Instruction $at runs inside the trap at $trap but is not between it and its handler at $handler '
				+ 'in function ${fn.functionIndex}');
		var slot = at - trap - 1;
		if (depthAt.get(slot) >= 0)
			return top;
		depthAt.set(slot, depth);
		work.set(top, at);
		return top + 1;
	}

	public static function collectLabels(fn:HlFunction):Map<Int, Int> {
		var labels = new Map<Int, Int>(), body = fn.body;
		for (position in 0...body.length)
			if (body.opcode(position) == HlOp.Label) {
				var id = body.argA(position);
				if (labels.exists(id))
					throw new InternalError('Duplicate label $id in function ${fn.functionIndex}');
				labels.set(id, position);
			}
		return labels;
	}

	/** The type of field `field` of class `type`, its ancestors' fields counted first as HashLink counts them; null if it has none. */
	static function classFieldType(code:HlCode, type:Int, field:Int):Null<Int> {
		var chain = [];
		var current = type;
		while (current >= 0 && current < code.types.length && chain.length <= code.types.length)
			switch code.types[current] {
				case Object(_, base, _, _, _, _, _, _):
					chain.unshift(current);
					current = base;
				default:
					return null;
			}
		var index = field;
		for (owner in chain)
			switch code.types[owner] {
				case Object(_, _, _, fields, _, _, _, _):
					if (index < fields.length)
						return fields[index].type;
					index -= fields.length;
				default:
			}
		return null;
	}

	static function requireCallable(indices:Array<Bool>, callee:Int, caller:Int):Void {
		if (!isFunctionIndex(indices, callee))
			throw new InternalError('Function $caller calls unknown function $callee');
	}

	static function requireFunctionIndex(code:HlCode, index:Int, context:String):Void {
		if (index < 0)
			throw new InternalError('Invalid function index $index for $context');
	}

	static function requireRegister(fn:HlFunction, register:Int):Void {
		if (register < 0 || register >= fn.registerCount)
			throw new InternalError('Invalid register $register in function ${fn.functionIndex}');
	}

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireType(code:HlCode, type:Int, context:String, index:Int = -1):Void {
		if (type < 0 || type >= code.types.length)
			throw new InternalError('Invalid type $type for ${index == -1 ? context : context + " " + index}');
	}

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireString(code:HlCode, string:Int, context:String, index:Int = -1):Void {
		if (string < 0 || string >= code.strings.length)
			throw new InternalError('Invalid string $string for ${index == -1 ? context : context + " " + index}');
	}

	static function scalarKind(type:HlTypeDef):HlType
		return switch type {
			case Simple(kind), Flavored(kind, _): kind;
			default: HlType.Void;
		};

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireGlobal(code:HlCode, global:Int, context:String, index:Int = -1):Void {
		if (global < 0 || global >= code.globals.length)
			throw new InternalError('Invalid global $global for ${index == -1 ? context : context + " " + index}');
	}
}

/** Reusable dense label-id -> instruction-position table for `HlValidator.validateInstructions`. */
private class HlLabelTable {
	static inline final MAX_DENSE = 65536;

	final positions:Array<Int> = [];
	final stamps:Array<Int> = [];
	var stamp = 0;
	var overflow:Null<Map<Int, Int>> = null;

	public function new() {}

	public function fill(fn:HlFunction):Void {
		stamp++;
		if (overflow != null)
			overflow = null;
		var body = fn.body;
		for (position in 0...body.length)
			if (body.opcode(position) == HlOp.Label) {
				var id = body.argA(position);
				if (id >= 0 && id < MAX_DENSE) {
					if (id >= stamps.length) {
						stamps.resize(id + 1);
						positions.resize(id + 1);
					} else if (stamps[id] == stamp)
						throw new InternalError('Duplicate label $id in function ${fn.functionIndex}');
					stamps[id] = stamp;
					positions[id] = position;
				} else {
					var map = overflow;
					if (map == null) {
						map = [];
						overflow = map;
					}
					if (map.exists(id))
						throw new InternalError('Duplicate label $id in function ${fn.functionIndex}');
					map.set(id, position);
				}
			}
	}

	public inline function exists(id:Int):Bool {
		if (id >= 0 && id < stamps.length)
			return stamps[id] == stamp;
		var map = overflow;
		return map != null && map.exists(id);
	}

	public inline function get(id:Int):Int {
		if (id >= 0 && id < stamps.length)
			return stamps[id] == stamp ? positions[id] : -1;
		var map = overflow;
		return map != null ? (map.get(id) ?? -1) : -1;
	}
}
